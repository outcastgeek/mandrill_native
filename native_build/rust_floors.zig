//! Cached Zig build-time native `.a` baseline memory floor probe (`_native_floors.mojo`).
//!
//! Compiles and runs `probe_rust_floors.c` against the workspace deduplicated Rust staticlib
//! bundle on host targets to emit exact Mojo 1.3 `comptime` constants (`_NativeFloors`), and
//! stages `mpkgs/mer/mer/` with `config/_native_floors.mojo` overridden so `mer.mojoc` bakes
//! exact `.a` floors transparently inside the package.
//!
//! Consumers NEVER import `mer_rust_floors`, NEVER pass `RustFloors=`, and NEVER wire floor
//! probes into their `build.zig`. Keyed on `options.archive`, `probe_rust_floors.c`, and all 6
//! authoritative C bridge headers so warm Mojo-only rebuilds are a 0 ms Zig cache hit.
//!
//! On cross-compilation targets, emits a pure Mojo alias to `UnprobedRustFloors` without
//! attempting to execute a foreign-architecture binary (startup `query_*_demand` still
//! enforces exact target floors).
const std = @import("std");

pub const ProbeOptions = struct {
    archive: std.Build.LazyPath,
    archive_step: *std.Build.Step,
    support_dir: std.Build.LazyPath,
    workspace_root: std.Build.LazyPath, // directory containing `mpkgs/`
    target: std.Build.ResolvedTarget,
};

pub const GeneratedFloors = struct {
    include_dir: std.Build.LazyPath, // directory containing `_native_floors.mojo`
    file: std.Build.LazyPath, // generated `_native_floors.mojo` for `addFileInput`
    step: *std.Build.Step,
};

pub const StagedMerPackage = struct {
    pkg_dir: std.Build.LazyPath, // staged `mer/` package directory for `mojo precompile`
    step: *std.Build.Step,
    floors_file: std.Build.LazyPath, // generated `_native_floors.mojo` for `addFileInput`
};

const BridgeHeader = struct {
    include_dir: []const u8,
    header_file: []const u8,
};

const bridge_headers = [_]BridgeHeader{
    .{
        .include_dir = "mpkgs/asgi/include",
        .header_file = "mpkgs/asgi/include/asgi_bridge.h",
    },
    .{
        .include_dir = "mpkgs/effect_tracing/include",
        .header_file = "mpkgs/effect_tracing/include/effect_tracing_bridge.h",
    },
    .{
        .include_dir = "mpkgs/effect_otel/include",
        .header_file = "mpkgs/effect_otel/include/effect_otel_bridge.h",
    },
    .{
        .include_dir = "mpkgs/effect_sql/include",
        .header_file = "mpkgs/effect_sql/include/effect_sql_bridge.h",
    },
    .{
        .include_dir = "mpkgs/effect_server_identity/include",
        .header_file = "mpkgs/effect_server_identity/include/effect_server_identity_bridge.h",
    },
    .{
        .include_dir = "mpkgs/effect_server_web/include",
        .header_file = "mpkgs/effect_server_web/include/effect_server_web_bridge.h",
    },
};

const cross_compile_fallback_mojo =
    \\"""Cross-compilation fallback: native `.a` baseline memory floors are verified at startup."""
    \\
    \\from .budget import UnprobedRustFloors
    \\
    \\comptime _NativeFloors = UnprobedRustFloors
    \\
;

pub fn addProbedRustFloors(b: *std.Build, options: ProbeOptions) GeneratedFloors {
    if (!isHostTarget(b.graph.host, options.target)) {
        const wf = b.addWriteFiles();
        const fallback_file = wf.add("_native_floors.mojo", cross_compile_fallback_mojo);
        return .{
            .include_dir = wf.getDirectory(),
            .file = fallback_file,
            .step = &wf.step,
        };
    }

    const cc = b.addSystemCommand(&.{ b.graph.zig_exe, "cc", "-std=c11" });
    cc.step.dependOn(options.archive_step);

    for (bridge_headers) |hdr| {
        cc.addArg("-I");
        cc.addDirectoryArg(options.workspace_root.path(b, hdr.include_dir));
        cc.addFileInput(options.workspace_root.path(b, hdr.header_file));
    }

    const probe_c = options.support_dir.path(b, "probe_rust_floors.c");
    cc.addFileArg(probe_c);
    cc.addFileInput(probe_c);
    cc.addFileArg(options.archive);
    addProbePlatformLinkArgs(cc, options.target.result);
    cc.addArg("-o");
    const probe_exe_name = if (options.target.result.os.tag == .windows)
        "probe_rust_floors.exe"
    else
        "probe_rust_floors";
    const probe_bin = cc.addOutputFileArg(probe_exe_name);

    const run = b.addRunFile(probe_bin);
    const generated_file = run.addOutputFileArg("_native_floors.mojo");

    const wf = b.addWriteFiles();
    _ = wf.addCopyFile(generated_file, "_native_floors.mojo");

    return .{
        .include_dir = wf.getDirectory(),
        .file = generated_file,
        .step = &wf.step,
    };
}

/// Stage `mer_pkg_rel` (e.g. `"mpkgs/mer/mer"` or `"mer"`) into a Zig `WriteFile` tree
/// under `mer/` with `config/_native_floors.mojo` substituted by the `.a`-probed `probed.file`.
/// Leaves the checked-in workspace source tree completely untouched and LSP-clean.
pub fn stageMerPackageWithNativeFloors(
    b: *std.Build,
    mer_pkg_rel: []const u8,
    probed: GeneratedFloors,
) StagedMerPackage {
    const wf = b.addWriteFiles();
    wf.step.dependOn(probed.step);
    stageMerDirRecursive(b, wf, mer_pkg_rel, "", probed.file);
    return .{
        .pkg_dir = wf.getDirectory().path(b, "mer"),
        .step = &wf.step,
        .floors_file = probed.file,
    };
}

fn stageMerDirRecursive(
    b: *std.Build,
    wf: *std.Build.Step.WriteFile,
    src_dir_rel: []const u8,
    rel_inside_pkg: []const u8,
    probed_file: std.Build.LazyPath,
) void {
    const io = b.graph.io;
    var dir = b.root.openDir(io, src_dir_rel, .{ .iterate = true }) catch |err| {
        const fail = b.addFail(b.fmt("Cannot open mer package dir '{s}': {s}", .{ src_dir_rel, @errorName(err) }));
        wf.step.dependOn(&fail.step);
        return;
    };
    defer dir.close(io);
    b.dependOnDirectoryContents(b.path(src_dir_rel));

    var it = dir.iterate();
    while (it.next(io) catch |err| {
        const fail = b.addFail(b.fmt("Cannot walk mer package dir '{s}': {s}", .{ src_dir_rel, @errorName(err) }));
        wf.step.dependOn(&fail.step);
        return;
    }) |entry| {
        if (entry.kind == .directory) {
            if (std.mem.eql(u8, entry.name, "__pycache__") or std.mem.eql(u8, entry.name, ".git")) continue;
            const child_src = b.pathJoin(&.{ src_dir_rel, entry.name });
            const child_rel = if (rel_inside_pkg.len == 0)
                b.dupe(entry.name)
            else
                b.fmt("{s}/{s}", .{ rel_inside_pkg, entry.name });
            stageMerDirRecursive(b, wf, child_src, child_rel, probed_file);
        } else if (entry.kind == .file and std.mem.endsWith(u8, entry.name, ".mojo")) {
            const file_src = b.pathJoin(&.{ src_dir_rel, entry.name });
            const file_rel = if (rel_inside_pkg.len == 0)
                b.dupe(entry.name)
            else
                b.fmt("{s}/{s}", .{ rel_inside_pkg, entry.name });
            const dest = b.fmt("mer/{s}", .{file_rel});
            if (std.mem.eql(u8, file_rel, "config/_native_floors.mojo")) {
                _ = wf.addCopyFile(probed_file, dest);
            } else {
                _ = wf.addCopyFile(b.path(file_src), dest);
            }
        }
    }
}

fn isHostTarget(host: std.Build.ResolvedTarget, selected: std.Build.ResolvedTarget) bool {
    if (selected.query.isNative()) return true;
    return host.result.os.tag == selected.result.os.tag and
        host.result.cpu.arch == selected.result.cpu.arch and
        host.result.abi == selected.result.abi;
}

fn addProbePlatformLinkArgs(command: *std.Build.Step.Run, target: std.Target) void {
    switch (target.os.tag) {
        .macos => command.addArgs(&.{
            "-lc",
            "-liconv",
            "-framework",
            "Security",
            "-framework",
            "CoreFoundation",
        }),
        .linux => if (target.abi == .android)
            command.addArgs(&.{ "-lc", "-lm", "-ldl", "-llog" })
        else
            command.addArgs(&.{ "-lc", "-lm", "-lpthread", "-ldl", "-lunwind" }),
        .windows => command.addArgs(&.{
            "-lkernel32",
            "-lws2_32",
            "-luserenv",
            "-lntdll",
            "-lbcrypt",
            "-lunwind",
            "-lc",
        }),
        .ios => command.addArgs(&.{"-lSystem"}),
        else => command.addArgs(&.{"-lc"}),
    }
}
