//! `mpkgs/effect_otel` Zig build: standalone Rust `effect_otel_bridge` archive (zero HTTP/ASGI),
//! deduplicated ASGI+OTel staticlib bundle via `rust.addBundle`, portable `effect_otel.mojoc`
//! precompilation, and cached Mojo positive/negative/runtime/ASGI checks.
const std = @import("std");

/// Build generated link entries for the standalone Rust `effect_otel_bridge` static archive
/// across all Rust-supported targets (excluding maccatalyst).
pub fn backendLinks(
    b: *std.Build,
    comptime mojo: type,
    comptime rust: type,
    optimize: std.lang.Optimize,
) []const mojo.GeneratedLink {
    const src_dir = std.fs.path.dirname(@src().file) orelse @panic("Missing effect_otel source directory");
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
            .name = b.fmt("effect-otel-{s}", .{spec.name}),
            .project_dir = ".",
            .manifest_name = b.pathJoin(&.{ src_dir, "rust/Cargo.toml" }),
            .crate_name = "effect_otel_bridge",
            .cargo_args = &.{"--offline"},
        });
        backend.build.has_side_effects = true;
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
        backend.build.has_side_effects = true;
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
    const cargo = b.option([]const u8, "cargo", "Cargo executable") orelse "cargo";
    const mojo = b.option([]const u8, "mojo", "Mojo compiler executable") orelse "mojo";
    const is_release = optimize != .debug;
    const profile = if (is_release) "release" else "debug";

    // 1. Standalone Rust static archive (default features — zero HTTP/ASGI/Tokio).
    const rust_build = b.addSystemCommand(&.{
        cargo,
        "build",
        "--offline",
        "--lib",
        "--manifest-path",
        "rust/Cargo.toml",
    });
    if (is_release) rust_build.addArg("--release");
    rust_build.setCwd(b.path("."));
    rust_build.has_side_effects = true;

    const standalone_archive: std.Build.LazyPath = if (b.graph.environ_map.get("CARGO_TARGET_DIR")) |target_dir|
        .{ .cwd_relative = b.pathJoin(&.{ target_dir, profile, "libeffect_otel_bridge.a" }) }
    else
        b.path(b.fmt("rust/target/{s}/libeffect_otel_bridge.a", .{profile}));

    const install_rust = b.addInstallFile(standalone_archive, "native/libeffect_otel_bridge.a");
    install_rust.step.dependOn(&rust_build.step);
    const rust_step = b.step("effect-otel-backend", "Build the host target's standalone Rust effect_otel_bridge archive");
    rust_step.dependOn(&install_rust.step);

    // 2. Unified deduplicated ASGI + OTel staticlib bundle (ONE staticlib combining
    //    `asgi-server-core` (`otel`) + `effect-otel-mojo-bridge` (`server`) + `effect-tracing-mojo-bridge`).
    //    Staged via `addWriteFiles` with absolute crate paths and built directly via `cargo --offline`
    //    so it works cleanly regardless of relative Zig cache paths and shares `CARGO_TARGET_DIR`.
    const bundle_files = b.addWriteFiles();
    const asgi_rust_abs = absolutePath(b, "../asgi/rust");
    const otel_rust_abs = absolutePath(b, "rust");
    const tracing_rust_abs = absolutePath(b, "../effect_tracing/rust");
    const bundle_toml = b.fmt(
        \\[package]
        \\name = "effect-otel-asgi-bundle"
        \\version = "0.1.0"
        \\edition = "2024"
        \\publish = false
        \\
        \\[lib]
        \\name = "effect_otel_asgi_bundle"
        \\crate-type = ["staticlib"]
        \\
        \\[dependencies]
        \\asgi-server-core = {{ path = "{s}", features = ["otel"] }}
        \\effect-otel-mojo-bridge = {{ path = "{s}", features = ["server"] }}
        \\effect-tracing-mojo-bridge = {{ path = "{s}" }}
        \\
        \\[profile.release]
        \\opt-level = 3
        \\lto = "thin"
        \\codegen-units = 1
        \\debug = false
        \\
        \\[workspace]
        \\
    , .{ asgi_rust_abs, otel_rust_abs, tracing_rust_abs });
    const bundle_manifest = bundle_files.add("Cargo.toml", bundle_toml);
    _ = bundle_files.add(
        "src/lib.rs",
        \\//! Auto-generated unified ASGI + OTel + Tracing staticlib bundle.
        \\#![allow(unused_extern_crates)]
        \\pub extern crate asgi_server;
        \\pub extern crate effect_otel_bridge;
        \\pub extern crate effect_tracing_bridge;
        \\
        \\#[unsafe(no_mangle)]
        \\pub extern "C" fn effect_otel_asgi_bundle_abi_version() -> u32 {
        \\    1
        \\}
        \\
    );
    _ = bundle_files.addCopyFile(b.path("rust/Cargo.lock"), "Cargo.lock");

    const bundle_target_dir = if (b.graph.environ_map.get("CARGO_TARGET_DIR")) |target_dir|
        target_dir
    else
        absolutePath(b, "rust/target");

    const bundle_build = b.addSystemCommand(&.{
        cargo,
        "build",
        "--offline",
        "--lib",
        "--target-dir",
        bundle_target_dir,
        "--manifest-path",
    });
    bundle_build.addFileArg(bundle_manifest);
    if (is_release) bundle_build.addArg("--release");
    bundle_build.setCwd(b.path("."));
    bundle_build.has_side_effects = true;

    const asgi_bundle_archive: std.Build.LazyPath = .{
        .cwd_relative = b.pathJoin(&.{ bundle_target_dir, profile, "libeffect_otel_asgi_bundle.a" }),
    };
    const bundle_step = b.step("effect-otel-asgi-bundle", "Build the deduplicated ASGI+OTel Rust staticlib bundle");
    const install_bundle = b.addInstallFile(asgi_bundle_archive, "native/libeffect_otel_asgi_bundle.a");
    install_bundle.step.dependOn(&bundle_build.step);
    bundle_step.dependOn(&install_bundle.step);

    // 3. Precompile portable `effect_otel.mojoc` against `dist/mojo/`.
    const dist_dir = absolutePath(b, "../../dist/mojo");
    const effect_mojoc = b.graph.cwdRelativePath(absolutePath(b, "../../dist/mojo/effect.mojoc"));
    const tracing_mojoc = b.graph.cwdRelativePath(absolutePath(b, "../../dist/mojo/effect_tracing.mojoc"));
    const asgi_mojoc = b.graph.cwdRelativePath(absolutePath(b, "../../dist/mojo/asgi.mojoc"));

    const precompile = b.addSystemCommand(&.{ mojo, "precompile" });
    precompile.addDirectoryArg(b.path("effect_otel"));
    precompile.addArgs(&.{ "-I", dist_dir });
    precompile.addFileInput(effect_mojoc);
    precompile.addFileInput(tracing_mojoc);
    precompile.addFileInput(asgi_mojoc);
    trackMojoDir(b, precompile, "effect_otel") catch |err| @panic(@errorName(err));
    precompile.addArg("-o");
    const otel_mojoc = precompile.addOutputFileArg("effect_otel.mojoc");
    const install_pkg = b.addInstallFile(otel_mojoc, "mojo/effect_otel.mojoc");
    const pkg_step = b.step("package", "Precompile portable effect_otel.mojoc against dist/mojo");
    pkg_step.dependOn(&install_pkg.step);

    // 4. Positive compile checks, compile-fail negative tests, and runnable unit/ASGI binaries.
    addConsumerChecks(
        b,
        mojo,
        optimize,
        standalone_archive,
        &rust_build.step,
        asgi_bundle_archive,
        &bundle_build.step,
        dist_dir,
        effect_mojoc,
        tracing_mojoc,
        asgi_mojoc,
        otel_mojoc,
    ) catch |err| @panic(@errorName(err));
}

fn trackMojoDir(b: *std.Build, cmd: *std.Build.Step.Run, rel_dir: []const u8) !void {
    const dir = try b.root.openDir(b.graph.io, rel_dir, .{ .iterate = true });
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

fn addConsumerChecks(
    b: *std.Build,
    mojo: []const u8,
    optimize: std.lang.Optimize,
    standalone_archive: std.Build.LazyPath,
    standalone_rust_step: *std.Build.Step,
    asgi_bundle_archive: std.Build.LazyPath,
    asgi_bundle_step: *std.Build.Step,
    dist_dir: []const u8,
    effect_mojoc: std.Build.LazyPath,
    tracing_mojoc: std.Build.LazyPath,
    asgi_mojoc: std.Build.LazyPath,
    otel_mojoc: std.Build.LazyPath,
) !void {
    const sources = b.step("check-sources", "Compile positive effect_otel Mojo test sources to cached objects");
    const negatives = b.step("check-negative", "Verify compile-fail negative tests are rejected by Mojo 1.3");
    const unit_bins = b.step("build-unit-tests", "Build runnable Mojo effect_otel standalone and ASGI test binaries");
    const os = b.graph.host.result.os.tag;
    const mojo_opt = if (optimize == .debug) "-O0" else "-O3";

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
                "mojo_bin=\"$1\"; dist_dir=\"$2\"; pkg_dir=\"$3\"; src=\"$4\"; \"$mojo_bin\" build --target-accelerator none --num-threads 1 -O0 --emit object -I \"$dist_dir\" -I \"$pkg_dir\" \"$src\" -o \"/tmp/effect-otel-neg-$$.o\" >/dev/null 2>&1; rc=$?; rm -f \"/tmp/effect-otel-neg-$$.o\"; if [ \"$rc\" -eq 1 ]; then exit 0; fi; echo \"NEGATIVE TEST EXPECTED EXIT 1 BUT GOT $rc: $src\"; exit 1",
                "neg-check",
                mojo,
                dist_dir,
            });
            neg.addDirectoryArg(otel_mojoc.dirname());
            neg.addArg(path);
            neg.setCwd(b.path("."));
            neg.addFileInput(b.path(path));
            neg.addFileInput(effect_mojoc);
            neg.addFileInput(tracing_mojoc);
            neg.addFileInput(asgi_mojoc);
            neg.addFileInput(otel_mojoc);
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
            dist_dir,
        });
        command.addArg("-I");
        command.addDirectoryArg(otel_mojoc.dirname());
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
            cc.step.dependOn(if (needs_asgi_bundle) asgi_bundle_step else standalone_rust_step);
            cc.addFileArg(obj);
            cc.addFileArg(if (needs_asgi_bundle) asgi_bundle_archive else standalone_archive);
            addMojoAndSystemLinkFlags(b, cc, os);
            cc.addArg("-o");
            const bin = cc.addOutputFileArg(bin_name);
            const install = b.addInstallBinFile(bin, bin_name);
            unit_bins.dependOn(&install.step);
        }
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
        cc.addArgs(&.{ b.fmt("-Wl,-rpath,{s}", .{lib_dir}), "-lc", "-liconv" });
    } else if (os == .linux) {
        cc.addArgs(&.{ "-Wl,--disable-new-dtags", b.fmt("-Wl,-rpath,{s}", .{lib_dir}), "-lc", "-lm", "-lpthread", "-ldl", "-lunwind" });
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
