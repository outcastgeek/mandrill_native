//! ASGI-local Zig build: cross-target Rust Effect server archive, optional
//! executable-root ProgramAllocator archive, and cached Mojo compile checks.
const std = @import("std");

/// Build generated link entries for the Rust ASGI Effect server static archive
/// across all Rust-supported targets (excluding maccatalyst).
pub fn backendLinks(
    b: *std.Build,
    comptime mojo: type,
    comptime rust: type,
    optimize: std.lang.Optimize,
) []const mojo.GeneratedLink {
    const src_dir = std.fs.path.dirname(@src().file) orelse @panic("Missing asgi source directory");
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
            .name = b.fmt("asgi-server-{s}", .{spec.name}),
            .project_dir = ".",
            .manifest_name = b.pathJoin(&.{ src_dir, "rust/Cargo.toml" }),
            .crate_name = "asgi_server",
            .cargo_args = &.{"--offline"},
        });
        backend.build.has_side_effects = true;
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
    const src_dir = std.fs.path.dirname(@src().file) orelse @panic("Missing asgi source directory");
    const support_dir = b.root.joinString(b.allocator, "native_build") catch @panic("out of memory");
    const step = b.step("asgi-server-backend", "Build the Rust ASGI Effect server static archive");
    const alloc_step = b.step("asgi-program-allocator", "Build the optional executable-only Rust ProgramAllocator shim");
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
        const backend = rust.addLibrary(context, .{
            .name = "asgi-server-backend",
            .project_dir = ".",
            .manifest_name = b.pathJoin(&.{ src_dir, "rust/Cargo.toml" }),
            .crate_name = "asgi_server",
            .cargo_args = &.{"--offline"},
        });
        backend.build.has_side_effects = true;
        const install = b.addInstallFile(backend.archive, b.fmt("{s}/libasgi_server.a", .{spec.name}));
        step.dependOn(&install.step);

        const opt_alloc = rust.addLibrary(context, .{
            .name = "asgi-program-allocator",
            .project_dir = ".",
            .manifest_name = b.pathJoin(&.{ src_dir, "rust_program_allocator/Cargo.toml" }),
            .crate_name = "asgi_rust_program_allocator",
            .cargo_args = &.{"--offline"},
        });
        opt_alloc.build.has_side_effects = true;
        const install_alloc = b.addInstallFile(opt_alloc.archive, b.fmt("{s}/libasgi_rust_program_allocator.a", .{spec.name}));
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
    const cargo = b.option([]const u8, "cargo", "Cargo executable") orelse "cargo";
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
    rust_build.setCwd(b.path("."));
    rust_build.has_side_effects = true;

    const archive_rel = b.fmt("rust/target/{s}/libasgi_server.a", .{profile});
    const archive_path = b.path(archive_rel);
    const install = b.addInstallFile(archive_path, "native/libasgi_server.a");
    install.step.dependOn(&rust_build.step);
    const step = b.step("asgi-server-backend", "Build the host target's Rust ASGI Effect server archive");
    step.dependOn(&install.step);

    const alloc_build = b.addSystemCommand(&.{
        cargo,
        "build",
        "--offline",
        "--lib",
        "--manifest-path",
        "rust_program_allocator/Cargo.toml",
    });
    if (is_release) alloc_build.addArg("--release");
    alloc_build.setCwd(b.path("."));
    alloc_build.has_side_effects = true;
    const alloc_rel = b.fmt("rust_program_allocator/target/{s}/libasgi_rust_program_allocator.a", .{profile});
    const install_alloc = b.addInstallFile(b.path(alloc_rel), "native/libasgi_rust_program_allocator.a");
    install_alloc.step.dependOn(&alloc_build.step);
    const alloc_step = b.step("asgi-program-allocator", "Build the optional executable-only Rust ProgramAllocator shim");
    alloc_step.dependOn(&install_alloc.step);

    addConsumerChecks(b, optimize, archive_path, &rust_build.step) catch |err| @panic(@errorName(err));
}

fn addConsumerChecks(
    b: *std.Build,
    optimize: std.lang.Optimize,
    server_archive: std.Build.LazyPath,
    rust_build_step: *std.Build.Step,
) !void {
    const sources = b.step("check-sources", "Compile positive ASGI test sources to cached objects");
    const examples = b.step("check-examples", "Compile ASGI example sources to cached objects");
    const negatives = b.step("check-negative", "Verify compile-fail negative tests are rejected by Mojo 1.3");
    const unit_bins = b.step("build-unit-tests", "Build runnable Mojo ASGI unit/policy/with_host test binaries");
    const gateway_bin = b.step("build-gateway", "Build runnable 512 MB ASGI gateway example binary");
    const mojo = b.option([]const u8, "mojo", "Mojo compiler executable") orelse "mojo";
    const package_dir = absolutePath(b, "../../dist/mojo");
    const os = b.graph.host.result.os.tag;
    const mojo_opt = if (optimize == .debug) "-O0" else "-O3";
    const gateway_mode_name = if (optimize == .debug) "gateway-debug" else "gateway-release";

    var gateway_module_inputs: std.ArrayList([]const u8) = .empty;
    defer gateway_module_inputs.deinit(b.allocator);
    if (b.root.openDir(b.graph.io, "examples/gateway", .{ .iterate = true })) |gw_dir_val| {
        var gw_dir = gw_dir_val;
        defer gw_dir.close(b.graph.io);
        var gw_walker = try gw_dir.walk(b.allocator);
        defer gw_walker.deinit();
        while (try gw_walker.next(b.graph.io)) |entry| {
            if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, ".mojo")) continue;
            const rel = b.fmt("examples/gateway/{s}", .{entry.path});
            try gateway_module_inputs.append(b.allocator, rel);
        }
    } else |_| {}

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
            b.dependOnFileContents(b.path(path));
            // Sibling modules inside `examples/gateway/` are compiled as part of `examples/gateway/main.mojo`.
            if (std.mem.startsWith(u8, path, "examples/gateway/") and !std.mem.eql(u8, path, "examples/gateway/main.mojo")) {
                continue;
            }
            if (std.mem.indexOf(u8, path, "/negative/") != null) {
                const neg = b.addSystemCommand(&.{
                    "sh",
                    "-c",
                    b.fmt("{s} build --target-accelerator none --num-threads 1 -O0 --emit object -I {s} {s} -o /tmp/asgi-neg-$$.o >/dev/null 2>&1; rc=$?; rm -f /tmp/asgi-neg-$$.o; if [ $rc -eq 1 ]; then exit 0; fi; echo \"NEGATIVE TEST EXPECTED EXIT 1 BUT GOT $rc: {s}\"; exit 1", .{ mojo, package_dir, path, path }),
                });
                neg.setCwd(b.path("."));
                neg.addFileInput(b.path(path));
                neg.addFileInput(b.graph.cwdRelativePath(absolutePath(b, "../../dist/mojo/asgi.mojoc")));
                neg.addFileInput(b.graph.cwdRelativePath(absolutePath(b, "../../dist/mojo/effect.mojoc")));
                negatives.dependOn(&neg.step);
                continue;
            }
            const is_gateway_entry = std.mem.eql(u8, path, "examples/gateway/main.mojo") or std.mem.eql(u8, path, "examples/gateway.mojo");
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
                package_dir,
            });
            if (std.mem.startsWith(u8, path, "examples/gateway/")) {
                command.addArgs(&.{ "-I", "examples" });
                for (gateway_module_inputs.items) |mod_path| {
                    command.addFileInput(b.path(mod_path));
                }
            }
            command.setCwd(b.path("."));
            command.addFileInput(b.graph.cwdRelativePath(absolutePath(b, "../../dist/mojo/effect.mojoc")));
            command.addFileInput(b.graph.cwdRelativePath(absolutePath(b, "../../dist/mojo/asgi.mojoc")));
            command.addFileArg(b.path(path));
            command.addArg("-o");
            const obj_stem = if (is_gateway_entry) gateway_mode_name else std.fs.path.stem(path);
            const obj = command.addOutputFileArg(b.fmt("{s}.o", .{obj_stem}));
            const step = if (std.mem.startsWith(u8, path, "examples/")) examples else sources;
            step.dependOn(&command.step);

            if (std.mem.startsWith(u8, path, "tests/unit/test_") or is_gateway_entry) {
                const bin_name = if (is_gateway_entry) "gateway" else std.fs.path.stem(path);
                const cc = b.addSystemCommand(&.{ b.graph.zig_exe, "cc" });
                cc.step.dependOn(rust_build_step);
                cc.addFileArg(obj);
                cc.addFileArg(server_archive);
                addMojoAndSystemLinkFlags(b, cc, os);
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
    ) catch @panic("cannot resolve ASGI build root");
    return b.pathResolve(&.{ root, path });
}
