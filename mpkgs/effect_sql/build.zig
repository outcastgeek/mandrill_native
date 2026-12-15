//! effect_sql-local Zig build: cross-target Rust SQL bridge archive, optional
//! executable-only AWS-LC allocator shim, local `effect_sql.mojoc` precompilation,
//! compile-fail negative verification, and runnable Mojo runtime tests.
const std = @import("std");
const native_build = @import("native_build");

/// Build generated link entries for the Rust `effect_sql_bridge` static archive
/// across Rust-supported targets matching `target_filter` (excluding maccatalyst).
pub fn backendLinks(
    b: *std.Build,
    comptime mojo: type,
    comptime rust: type,
    optimize: std.lang.Optimize,
    target_filter: []const u8,
) []const mojo.GeneratedLink {
    const src_dir = std.fs.path.dirname(@src().file) orelse @panic("Missing effect_sql source directory");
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
            .name = b.fmt("effect-sql-bridge-{s}", .{spec.name}),
            .project_dir = ".",
            .manifest_name = b.pathJoin(&.{ src_dir, "rust/Cargo.toml" }),
            .crate_name = "effect_sql_bridge",
            .cargo_args = &.{"--offline"},
        });
        links.append(b.allocator, .{ .target = spec.name, .file = backend.archive }) catch @panic("out of memory");
    }
    return links.toOwnedSlice(b.allocator) catch @panic("out of memory");
}

/// Register the Rust `effect_sql_bridge` & optional AWS-LC allocator steps in root build.
pub fn addSqlBackend(
    b: *std.Build,
    comptime mojo: type,
    comptime rust: type,
    optimize: std.lang.Optimize,
) void {
    const src_dir = std.fs.path.dirname(@src().file) orelse @panic("Missing effect_sql source directory");
    const support_dir = b.root.joinString(b.allocator, "native_build") catch @panic("out of memory");
    const step = b.step("effect-sql-backend", "Build the Rust effect_sql_bridge static archive");
    const alloc_step = b.step("effect-sql-aws-lc-allocator", "Build the optional executable-only AWS-LC allocator shim");
    const selected = b.option([]const u8, "sql-target", "Target name for effect-sql-backend (default: host)");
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
            .name = "effect-sql-backend",
            .project_dir = ".",
            .manifest_name = b.pathJoin(&.{ src_dir, "rust/Cargo.toml" }),
            .crate_name = "effect_sql_bridge",
            .cargo_args = &.{"--offline"},
        });
        const install = b.addInstallFile(backend.archive, b.fmt("{s}/libeffect_sql_bridge.a", .{spec.name}));
        step.dependOn(&install.step);

        const opt_alloc = rust.addLibrary(context, .{
            .name = "effect-sql-aws-lc-allocator",
            .project_dir = ".",
            .manifest_name = b.pathJoin(&.{ src_dir, "rust_aws_lc_allocator/Cargo.toml" }),
            .crate_name = "effect_sql_aws_lc_allocator",
            .cargo_args = &.{"--offline"},
        });
        const install_alloc = b.addInstallFile(opt_alloc.archive, b.fmt("{s}/libeffect_sql_aws_lc_allocator.a", .{spec.name}));
        alloc_step.dependOn(&install_alloc.step);
    }
    if (!matched) {
        const fail = b.addFail(b.fmt("Unsupported sql-target: '{s}'", .{selected orelse "host"}));
        step.dependOn(&fail.step);
        alloc_step.dependOn(&fail.step);
    }
}

pub fn build(b: *std.Build) void {
    const optimize = b.standardOptimizeOption(.{});
    const cargo_features = b.option([]const u8, "features", "Optional Cargo features for effect_sql_bridge (e.g. 'fts' or 'fts,sync')");
    const use_dist_package = b.option(bool, "use-dist-package", "Consume precompiled ../../dist/mojo/effect_sql.mojoc directly instead of re-precompiling locally") orelse false;

    const support_dir = b.dependency("native_build", .{}).path(".");
    const rust_ctx = native_build.rust.createWithSupport(b, b.graph.host, optimize, support_dir);

    const backend = native_build.rust.addLibrary(rust_ctx, .{
        .name = "effect-sql-backend",
        .project_dir = ".",
        .manifest_name = "rust/Cargo.toml",
        .crate_name = "effect_sql_bridge",
        .features = if (cargo_features) |feats| &.{feats} else &.{},
        .cargo_args = &.{"--offline"},
    });
    const install = b.addInstallFile(backend.archive, "native/libeffect_sql_bridge.a");
    const step = b.step("effect-sql-backend", "Build the host target's Rust effect_sql_bridge archive");
    step.dependOn(&install.step);

    const opt_alloc = native_build.rust.addLibrary(rust_ctx, .{
        .name = "effect-sql-aws-lc-allocator",
        .project_dir = ".",
        .manifest_name = "rust_aws_lc_allocator/Cargo.toml",
        .crate_name = "effect_sql_aws_lc_allocator",
        .cargo_args = &.{"--offline"},
    });
    const install_alloc = b.addInstallFile(opt_alloc.archive, "native/libeffect_sql_aws_lc_allocator.a");
    const alloc_step = b.step("effect-sql-aws-lc-allocator", "Build the optional executable-only AWS-LC allocator shim");
    alloc_step.dependOn(&install_alloc.step);

    addConsumerChecks(b, optimize, backend.archive, use_dist_package) catch |err| @panic(@errorName(err));
}

fn addConsumerChecks(
    b: *std.Build,
    optimize: std.lang.Optimize,
    bridge_archive: std.Build.LazyPath,
    use_dist_package: bool,
) !void {
    const pkg_step = b.step("package", "Precompile portable effect_sql.mojoc against dist/mojo/effect.mojoc");
    const sources = b.step("check-sources", "Compile positive effect_sql Mojo test sources to cached objects");
    const negatives = b.step("check-negative", "Verify compile-fail negative tests are rejected by Mojo 1.3");
    const unit_bins = b.step("build-unit-tests", "Build runnable Mojo effect_sql runtime test binaries");

    const mojo_exe = b.option([]const u8, "mojo", "Mojo compiler executable") orelse "mojo";
    const mojo_threads = native_build.mojo.resolveMojoThreads(b, "1");
    const effect_dist_dir = absolutePath(b, "../../dist/mojo");
    const effect_mojoc = b.graph.cwdRelativePath(absolutePath(b, "../../dist/mojo/effect.mojoc"));
    const os = b.graph.host.result.os.tag;
    const mojo_opt = if (optimize == .debug) "-O0" else "-O3";

    // Precompile `effect_sql` locally against `dist/mojo/effect.mojoc`
    const precompile = b.addSystemCommand(&.{ mojo_exe, "precompile" });
    precompile.addDirectoryArg(b.path("effect_sql"));
    precompile.addArgs(&.{ "-I", effect_dist_dir });
    precompile.addFileInput(effect_mojoc);
    native_build.mojo.trackMojoDir(b, precompile, "effect_sql", .{ .track_root_dir = true });
    precompile.addArg("-o");
    const local_mojoc = precompile.addOutputFileArg("effect_sql.mojoc");
    precompile.setCwd(b.path("."));

    const install_pkg = b.addInstallFile(local_mojoc, "mojo/effect_sql.mojoc");
    pkg_step.dependOn(&install_pkg.step);

    const sql_mojoc = if (use_dist_package)
        b.graph.cwdRelativePath(absolutePath(b, "../../dist/mojo/effect_sql.mojoc"))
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
            effect_dist_dir,
        });
        if (!use_dist_package) {
            native_cmd.addArg("-I");
            native_cmd.addDirectoryArg(sql_mojoc.dirname());
        }
        native_cmd.setCwd(b.path("."));
        native_cmd.addFileInput(effect_mojoc);
        native_cmd.addFileInput(sql_mojoc);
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
                &.{effect_dist_dir},
                if (use_dist_package) &.{} else &.{sql_mojoc.dirname()},
                &.{ sql_mojoc, effect_mojoc },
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
            command.addDirectoryArg(sql_mojoc.dirname());
        }
        command.setCwd(b.path("."));
        command.addFileInput(effect_mojoc);
        command.addFileInput(sql_mojoc);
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
    ) catch @panic("cannot resolve effect_sql build root");
    return b.pathResolve(&.{ root, path });
}
