//! effect_server_identity-local Zig build: cross-target Rust Identity bridge archive,
//! unified multi-crate Rust staticlib bundle (`asgi-server-core` + `effect-sql-mojo-bridge` +
//! `effect-server-identity-mojo-bridge`), local `effect_server_identity.mojoc` precompilation,
//! compile-fail negative verification, and runnable Mojo runtime + ASGI tests.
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
    const src_dir = std.fs.path.dirname(@src().file) orelse @panic("Missing effect_server_identity source directory");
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
            .name = b.fmt("effect-server-identity-bridge-{s}", .{spec.name}),
            .project_dir = ".",
            .manifest_name = b.pathJoin(&.{ src_dir, "rust/Cargo.toml" }),
            .crate_name = "effect_server_identity_bridge",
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
    const src_dir = std.fs.path.dirname(@src().file) orelse @panic("Missing effect_server_identity source directory");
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
        const backend = rust.addLibrary(context, .{
            .name = "effect-identity-backend",
            .project_dir = ".",
            .manifest_name = b.pathJoin(&.{ src_dir, "rust/Cargo.toml" }),
            .crate_name = "effect_server_identity_bridge",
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
    const no_default_features = b.option(bool, "no-default-features", "Build effect_server_identity_bridge without default features (store-agnostic mode)") orelse false;
    const cargo_features = b.option([]const u8, "features", "Optional Cargo features for effect_server_identity_bridge");
    const use_dist_package = b.option(bool, "use-dist-package", "Consume precompiled ../../dist/mojo/effect_server_identity.mojoc directly instead of re-precompiling locally") orelse false;

    const rust = native_build.rust;
    const support_dir = b.dependency("native_build", .{}).path(".");
    const rust_ctx = rust.createWithSupport(b, b.graph.host, optimize, support_dir);

    const backend = rust.addLibrary(rust_ctx, .{
        .name = "effect-identity-backend",
        .project_dir = ".",
        .manifest_name = "rust/Cargo.toml",
        .crate_name = "effect_server_identity_bridge",
        .no_default_features = no_default_features,
        .features = if (cargo_features) |feats| &.{feats} else &.{},
        .cargo_args = &.{"--offline"},
    });
    const install = b.addInstallFile(backend.archive, "native/libeffect_server_identity_bridge.a");
    const step = b.step("effect-identity-backend", "Build the host target's Rust effect_server_identity_bridge archive");
    step.dependOn(&install.step);

    // Unified single-pass staticlib bundle linking asgi + effect_sql + effect_server_identity
    // with zero duplicate Rust `std` symbols and exact shared TypeId across extensions & SqlKernel!
    const bundle = rust.addBundle(rust_ctx, .{
        .name = "effect-identity-test-bundle",
        .lockfile = "rust/Cargo.lock",
        .crates = &.{
            .{
                .package = "asgi-server-core",
                .crate_name = "asgi_server",
                .path = "../asgi/rust",
            },
            .{
                .package = "effect-sql-mojo-bridge",
                .crate_name = "effect_sql_bridge",
                .path = "../effect_sql/rust",
            },
            .{
                .package = "effect-server-identity-mojo-bridge",
                .crate_name = "effect_server_identity_bridge",
                .path = "rust",
            },
        },
        .cargo_args = &.{"--offline"},
    });

    addConsumerChecks(b, optimize, bundle.archive, use_dist_package) catch |err| @panic(@errorName(err));
}

fn addConsumerChecks(
    b: *std.Build,
    optimize: std.lang.Optimize,
    bundle_archive: std.Build.LazyPath,
    use_dist_package: bool,
) !void {
    const pkg_step = b.step("package", "Precompile portable effect_server_identity.mojoc against dist/mojo");
    const sources = b.step("check-sources", "Compile positive effect_server_identity Mojo test sources to cached objects");
    const negatives = b.step("check-negative", "Verify compile-fail negative tests are rejected by Mojo 1.3");
    const unit_bins = b.step("build-unit-tests", "Build runnable Mojo effect_server_identity runtime + ASGI test binaries");

    const mojo_exe = b.option([]const u8, "mojo", "Mojo compiler executable") orelse "mojo";
    const mojo_threads = native_build.mojo.resolveMojoThreads(b, "1");
    const dist_mojo_dir = absolutePath(b, "../../dist/mojo");
    const effect_mojoc = b.graph.cwdRelativePath(absolutePath(b, "../../dist/mojo/effect.mojoc"));
    const asgi_mojoc = b.graph.cwdRelativePath(absolutePath(b, "../../dist/mojo/asgi.mojoc"));
    const sql_mojoc = b.graph.cwdRelativePath(absolutePath(b, "../../dist/mojo/effect_sql.mojoc"));
    const os = b.graph.host.result.os.tag;
    const mojo_opt = if (optimize == .debug) "-O0" else "-O3";

    // Precompile `effect_server_identity` locally against `dist/mojo/{effect,asgi,effect_sql}.mojoc`
    const precompile = b.addSystemCommand(&.{ mojo_exe, "precompile" });
    precompile.addDirectoryArg(b.path("effect_server_identity"));
    precompile.addArgs(&.{ "-I", dist_mojo_dir });
    precompile.addFileInput(effect_mojoc);
    precompile.addFileInput(asgi_mojoc);
    precompile.addFileInput(sql_mojoc);
    native_build.mojo.trackMojoDir(b, precompile, "effect_server_identity", .{ .track_root_dir = true });
    precompile.addArg("-o");
    const local_mojoc = precompile.addOutputFileArg("effect_server_identity.mojoc");
    precompile.setCwd(b.path("."));

    const install_pkg = b.addInstallFile(local_mojoc, "mojo/effect_server_identity.mojoc");
    pkg_step.dependOn(&install_pkg.step);

    const id_mojoc = if (use_dist_package)
        b.graph.cwdRelativePath(absolutePath(b, "../../dist/mojo/effect_server_identity.mojoc"))
    else
        local_mojoc;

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
        if (!use_dist_package) {
            native_cmd.addArg("-I");
            native_cmd.addDirectoryArg(id_mojoc.dirname());
        }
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
                if (use_dist_package) &.{} else &.{id_mojoc.dirname()},
                &.{ id_mojoc, effect_mojoc, asgi_mojoc, sql_mojoc },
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
            dist_mojo_dir,
        });
        if (!use_dist_package) {
            command.addArg("-I");
            command.addDirectoryArg(id_mojoc.dirname());
        }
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
