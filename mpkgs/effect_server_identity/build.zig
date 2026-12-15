//! effect_server_identity-local Zig build: cross-target Rust Identity bridge archive,
//! unified multi-crate Rust staticlib bundle (`asgi-server-core` + `effect-sql-mojo-bridge` +
//! `effect-server-identity-mojo-bridge`), local `effect_server_identity.mojoc` precompilation,
//! compile-fail negative verification, and runnable Mojo runtime + ASGI tests.
const std = @import("std");
const native_build = @import("native_build");

/// Build generated link entries for the Rust `effect_server_identity_bridge` static archive
/// across all Rust-supported targets (excluding maccatalyst).
pub fn backendLinks(
    b: *std.Build,
    comptime mojo: type,
    comptime rust: type,
    optimize: std.lang.Optimize,
) []const mojo.GeneratedLink {
    const src_dir = std.fs.path.dirname(@src().file) orelse @panic("Missing effect_server_identity source directory");
    const support_dir = b.root.joinString(b.allocator, "native_build") catch @panic("out of memory");
    const host = b.graph.host;
    var links: std.ArrayList(mojo.GeneratedLink) = .empty;
    for (mojo.default_targets) |spec| {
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
        backend.build.has_side_effects = true;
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
        backend.build.has_side_effects = true;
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
    const cargo = b.option([]const u8, "cargo", "Cargo executable") orelse "cargo";
    const no_default_features = b.option(bool, "no-default-features", "Build effect_server_identity_bridge without default features (store-agnostic mode)") orelse false;
    const cargo_features = b.option([]const u8, "features", "Optional Cargo features for effect_server_identity_bridge");
    const is_release = optimize != .debug;
    const profile = if (is_release) "release" else "debug";

    const rust_build = b.addSystemCommand(&.{
        cargo,
        "build",
        "--offline",
        "--lib",
        "--manifest-path",
        "rust/Cargo.toml",
    });
    if (is_release) rust_build.addArg("--release");
    if (no_default_features) rust_build.addArg("--no-default-features");
    if (cargo_features) |feats| {
        rust_build.addArgs(&.{ "--features", feats });
    }
    rust_build.setEnvironmentVariable("CARGO_INCREMENTAL", "0");
    rust_build.setCwd(b.path("."));
    rust_build.has_side_effects = true;

    const archive_path: std.Build.LazyPath = if (b.graph.environ_map.get("CARGO_TARGET_DIR")) |target_dir|
        .{ .cwd_relative = b.pathJoin(&.{ target_dir, profile, "libeffect_server_identity_bridge.a" }) }
    else
        b.path(b.fmt("rust/target/{s}/libeffect_server_identity_bridge.a", .{profile}));

    const install = b.addInstallFile(archive_path, "native/libeffect_server_identity_bridge.a");
    install.step.dependOn(&rust_build.step);
    const step = b.step("effect-identity-backend", "Build the host target's Rust effect_server_identity_bridge archive");
    step.dependOn(&install.step);

    // Unified single-pass staticlib bundle linking asgi + effect_sql + effect_server_identity
    // with zero duplicate Rust `std` symbols and exact shared TypeId across extensions & SqlKernel!
    const rust = native_build.rust;
    const support_dir = b.dependency("native_build", .{}).path(".");
    const rust_ctx = rust.createWithSupport(b, b.graph.host, optimize, support_dir);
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
    bundle.build.setEnvironmentVariable("CARGO_INCREMENTAL", "0");

    addConsumerChecks(b, optimize, bundle.archive, &bundle.build.step) catch |err| @panic(@errorName(err));
}

fn addConsumerChecks(
    b: *std.Build,
    optimize: std.lang.Optimize,
    bundle_archive: std.Build.LazyPath,
    bundle_build_step: *std.Build.Step,
) !void {
    const pkg_step = b.step("package", "Precompile portable effect_server_identity.mojoc against dist/mojo");
    const sources = b.step("check-sources", "Compile positive effect_server_identity Mojo test sources to cached objects");
    const negatives = b.step("check-negative", "Verify compile-fail negative tests are rejected by Mojo 1.3");
    const unit_bins = b.step("build-unit-tests", "Build runnable Mojo effect_server_identity runtime + ASGI test binaries");

    const mojo = b.option([]const u8, "mojo", "Mojo compiler executable") orelse "mojo";
    const dist_mojo_dir = absolutePath(b, "../../dist/mojo");
    const effect_mojoc_abs = absolutePath(b, "../../dist/mojo/effect.mojoc");
    const asgi_mojoc_abs = absolutePath(b, "../../dist/mojo/asgi.mojoc");
    const sql_mojoc_abs = absolutePath(b, "../../dist/mojo/effect_sql.mojoc");
    const os = b.graph.host.result.os.tag;
    const mojo_opt = if (optimize == .debug) "-O0" else "-O3";

    // Precompile `effect_server_identity` locally against `dist/mojo/{effect,asgi,effect_sql}.mojoc`
    const precompile = b.addSystemCommand(&.{ mojo, "precompile" });
    precompile.addDirectoryArg(b.path("effect_server_identity"));
    precompile.addArgs(&.{ "-I", dist_mojo_dir });
    precompile.addFileInput(b.graph.cwdRelativePath(effect_mojoc_abs));
    precompile.addFileInput(b.graph.cwdRelativePath(asgi_mojoc_abs));
    precompile.addFileInput(b.graph.cwdRelativePath(sql_mojoc_abs));
    trackMojoDir(b, precompile, "effect_server_identity") catch |err| @panic(@errorName(err));
    precompile.addArg("-o");
    const id_mojoc = precompile.addOutputFileArg("effect_server_identity.mojoc");
    precompile.setCwd(b.path("."));

    const install_pkg = b.addInstallFile(id_mojoc, "mojo/effect_server_identity.mojoc");
    pkg_step.dependOn(&install_pkg.step);

    // Check `native.mojo` as part of `check-sources`
    {
        const native_cmd = b.addSystemCommand(&.{
            mojo,
            "build",
            "--target-accelerator",
            "none",
            "--num-threads",
            "1",
            mojo_opt,
            "--emit",
            "object",
            "-I",
            dist_mojo_dir,
        });
        native_cmd.addArg("-I");
        native_cmd.addDirectoryArg(id_mojoc.dirname());
        native_cmd.setCwd(b.path("."));
        native_cmd.addFileInput(b.graph.cwdRelativePath(effect_mojoc_abs));
        native_cmd.addFileInput(b.graph.cwdRelativePath(asgi_mojoc_abs));
        native_cmd.addFileInput(b.graph.cwdRelativePath(sql_mojoc_abs));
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
        b.dependOnFileContents(b.path(path));

        if (std.mem.indexOf(u8, path, "/negative/") != null) {
            const neg = b.addSystemCommand(&.{
                "sh",
                "-c",
                "\"$1\" build --target-accelerator none --num-threads 1 -O0 --emit object -I \"$2\" -I \"$3\" \"$4\" -o \"/tmp/effect-identity-neg-$$.o\" >/dev/null 2>&1; rc=$?; rm -f \"/tmp/effect-identity-neg-$$.o\"; if [ $rc -eq 1 ]; then exit 0; fi; echo \"NEGATIVE TEST EXPECTED EXIT 1 BUT GOT $rc: $4\"; exit 1",
                "effect-identity-neg",
                mojo,
                dist_mojo_dir,
            });
            neg.addDirectoryArg(id_mojoc.dirname());
            neg.addArg(path);
            neg.setCwd(b.path("."));
            neg.addFileInput(b.path(path));
            neg.addFileInput(id_mojoc);
            neg.addFileInput(b.graph.cwdRelativePath(effect_mojoc_abs));
            neg.addFileInput(b.graph.cwdRelativePath(asgi_mojoc_abs));
            neg.addFileInput(b.graph.cwdRelativePath(sql_mojoc_abs));
            negatives.dependOn(&neg.step);
            continue;
        }

        const command = b.addSystemCommand(&.{
            mojo,
            "build",
            "--target-accelerator",
            "none",
            "--num-threads",
            "1",
            mojo_opt,
            "--emit",
            "object",
            "-I",
            dist_mojo_dir,
        });
        command.addArg("-I");
        command.addDirectoryArg(id_mojoc.dirname());
        command.setCwd(b.path("."));
        command.addFileInput(b.graph.cwdRelativePath(effect_mojoc_abs));
        command.addFileInput(b.graph.cwdRelativePath(asgi_mojoc_abs));
        command.addFileInput(b.graph.cwdRelativePath(sql_mojoc_abs));
        command.addFileInput(id_mojoc);
        command.addFileArg(b.path(path));
        command.addArg("-o");
        const obj_stem = std.fs.path.stem(path);
        const obj = command.addOutputFileArg(b.fmt("{s}.o", .{obj_stem}));
        sources.dependOn(&command.step);

        if (std.mem.startsWith(u8, path, "tests/unit/test_")) {
            const bin_name = std.fs.path.stem(path);
            const cc = b.addSystemCommand(&.{ b.graph.zig_exe, "cc" });
            cc.step.dependOn(bundle_build_step);
            cc.addFileArg(obj);
            cc.addFileArg(bundle_archive);
            addMojoAndSystemLinkFlags(b, cc, os);
            cc.addArg("-o");
            const bin = cc.addOutputFileArg(bin_name);
            const install = b.addInstallBinFile(bin, bin_name);
            unit_bins.dependOn(&install.step);
        }
    }
}

fn trackMojoDir(b: *std.Build, cmd: *std.Build.Step.Run, rel_dir: []const u8) !void {
    const dir = b.root.openDir(b.graph.io, rel_dir, .{ .iterate = true }) catch return;
    defer dir.close(b.graph.io);
    b.dependOnDirectoryContents(b.path(rel_dir));
    var walker = try dir.walk(b.allocator);
    defer walker.deinit();
    while (try walker.next(b.graph.io)) |entry| {
        if (entry.kind == .directory) {
            b.dependOnDirectoryContents(b.path(b.fmt("{s}/{s}", .{ rel_dir, entry.path })));
            continue;
        }
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, ".mojo")) continue;
        const p = b.fmt("{s}/{s}", .{ rel_dir, entry.path });
        b.dependOnFileContents(b.path(p));
        cmd.addFileInput(b.path(p));
    }
}

fn addMojoAndSystemLinkFlags(b: *std.Build, cc: *std.Build.Step.Run, os: std.Target.Os.Tag) void {
    const prefix = b.graph.environ_map.get("CONDA_PREFIX") orelse {
        const fail = b.addFail("Linking Mojo binaries requires an active CONDA_PREFIX");
        cc.step.dependOn(&fail.step);
        return;
    };
    const lib_dir = b.pathJoin(&.{ prefix, "lib" });
    cc.addArgs(&.{ b.fmt("-L{s}", .{lib_dir}), "-lKGENCompilerRTShared", "-lAsyncRTMojoBindings" });
    if (os.isDarwin()) {
        cc.addArgs(&.{ b.fmt("-Wl,-rpath,{s}", .{lib_dir}), "-lc", "-liconv", "-framework", "Security", "-framework", "CoreFoundation" });
    } else if (os == .linux) {
        cc.addArgs(&.{ "-Wl,--disable-new-dtags", b.fmt("-Wl,-rpath,{s}", .{lib_dir}), "-lc", "-lm", "-lpthread", "-ldl", "-lunwind" });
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
