//! ASGI-local Zig build: cross-target Rust Effect server archive, optional
//! executable-root ProgramAllocator archive, and cached Mojo compile checks.
const std = @import("std");
const native_build = @import("native_build");

/// Build generated link entries for the Rust ASGI Effect server static archive
/// across all Rust-supported targets (excluding maccatalyst).
pub fn backendLinks(
    b: *std.Build,
    comptime mojo: type,
    comptime rust: type,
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
            .debug,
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
pub fn addAsgiBackend(b: *std.Build, comptime mojo: type, comptime rust: type) void {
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
            .debug,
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
    addConsumerChecks(b) catch |err| @panic(@errorName(err));
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const support = b.dependency("native_build", .{});
    const context = native_build.rust.createWithSupport(b, target, optimize, support.path(""));

    const backend = native_build.rust.addLibrary(context, .{
        .name = "asgi-server-backend",
        .project_dir = ".",
        .manifest_name = "rust/Cargo.toml",
        .crate_name = "asgi_server",
        .cargo_args = &.{"--offline"},
    });
    backend.build.has_side_effects = true;
    const install = b.addInstallFile(backend.archive, "native/libasgi_server.a");
    const step = b.step("asgi-server-backend", "Build the selected target's Rust ASGI Effect server archive");
    step.dependOn(&install.step);

    const opt_alloc = native_build.rust.addLibrary(context, .{
        .name = "asgi-program-allocator",
        .project_dir = ".",
        .manifest_name = "rust_program_allocator/Cargo.toml",
        .crate_name = "asgi_rust_program_allocator",
        .cargo_args = &.{"--offline"},
    });
    opt_alloc.build.has_side_effects = true;
    const install_alloc = b.addInstallFile(opt_alloc.archive, "native/libasgi_rust_program_allocator.a");
    const alloc_step = b.step("asgi-program-allocator", "Build the optional executable-only Rust ProgramAllocator shim");
    alloc_step.dependOn(&install_alloc.step);
}

fn addConsumerChecks(b: *std.Build) !void {
    const sources = b.step("check-sources", "Compile positive ASGI test sources to cached objects");
    const examples = b.step("check-examples", "Compile ASGI example sources to cached objects");
    const negatives = b.step("check-negative", "Verify compile-fail negative tests are rejected by Mojo 1.3");
    const unit_bins = b.step("build-unit-tests", "Build runnable Mojo ASGI unit/policy/with_host test binaries");
    const gateway_bin = b.step("build-gateway", "Build runnable 512 MB ASGI gateway example binary");
    const mojo = b.option([]const u8, "mojo", "Mojo compiler executable") orelse "mojo";
    const host_target_name = b.option([]const u8, "host-target", "Dist target subdir for libasgi_server.a") orelse defaultHostTargetName(b);
    const package_dir = absolutePath(b, "../../dist/mojo");
    const server_archive = absolutePath(b, b.fmt("../../dist/{s}/libasgi_server.a", .{host_target_name}));
    const os = b.graph.host.result.os.tag;

    for ([_][]const u8{ "tests", "examples" }) |root| {
        const directory = b.root.openDir(b.graph.io, root, .{ .iterate = true }) catch continue;
        defer directory.close(b.graph.io);
        b.dependOnDirectoryContents(b.path(root));
        var walker = try directory.walk(b.allocator);
        defer walker.deinit();
        while (try walker.next(b.graph.io)) |entry| {
            if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, ".mojo")) continue;
            const path = b.fmt("{s}/{s}", .{ root, entry.path });
            b.dependOnFileContents(b.path(path));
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
            const command = b.addSystemCommand(&.{
                mojo,
                "build",
                "--target-accelerator",
                "none",
                "--num-threads",
                "1",
                "-O0",
                "--emit",
                "object",
                "-I",
                package_dir,
            });
            command.setCwd(b.path("."));
            command.addFileInput(b.graph.cwdRelativePath(absolutePath(b, "../../dist/mojo/effect.mojoc")));
            command.addFileInput(b.graph.cwdRelativePath(absolutePath(b, "../../dist/mojo/asgi.mojoc")));
            command.addFileArg(b.path(path));
            command.addArg("-o");
            const obj = command.addOutputFileArg(b.fmt("{s}.o", .{std.fs.path.stem(path)}));
            const step = if (std.mem.startsWith(u8, path, "examples/")) examples else sources;
            step.dependOn(&command.step);

            if (std.mem.startsWith(u8, path, "tests/unit/test_") or std.mem.eql(u8, path, "examples/gateway.mojo")) {
                const bin_name = std.fs.path.stem(path);
                const cc = b.addSystemCommand(&.{ b.graph.zig_exe, "cc" });
                cc.addFileArg(obj);
                cc.addFileArg(b.graph.cwdRelativePath(server_archive));
                addMojoAndSystemLinkFlags(b, cc, os);
                cc.addArg("-o");
                const bin = cc.addOutputFileArg(bin_name);
                const install = b.addInstallBinFile(bin, bin_name);
                if (std.mem.eql(u8, path, "examples/gateway.mojo")) {
                    gateway_bin.dependOn(&install.step);
                } else {
                    unit_bins.dependOn(&install.step);
                }
            }
        }
    }
}

fn defaultHostTargetName(b: *std.Build) []const u8 {
    const os = b.graph.host.result.os.tag;
    const arch = b.graph.host.result.cpu.arch;
    if (os == .macos and arch == .aarch64) return "macos-arm64";
    if (os == .macos and arch == .x86_64) return "macos-x86_64";
    if (os == .linux and arch == .aarch64) return "linux-aarch64";
    if (os == .linux and arch == .x86_64) return "linux-x86_64";
    return "macos-arm64";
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
