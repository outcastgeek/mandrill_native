//! Reusable upstream-CMake static-library builds using the shared Zig compiler
//! wrappers, tracked source inputs, persistent incremental build trees, and
//! parallel `--build --parallel` execution.
const std = @import("std");
const rust = @import("rust.zig");

pub const LibraryOptions = struct {
    name: []const u8,
    source: std.Build.LazyPath,
    archive_name: []const u8,
    cmake_exe: []const u8 = "cmake",
    dependencies: []const Library = &.{},
    arguments: []const []const u8 = &.{},
    track_inputs: bool = true,
};

pub const Library = struct {
    prefix: std.Build.LazyPath,
    archive: std.Build.LazyPath,
    build: *std.Build.Step.Run,

    pub fn link(self: @This(), artifact: *std.Build.Step.Compile) void {
        artifact.step.dependOn(&self.build.step);
        self.linkModule(artifact.root_module);
    }

    pub fn linkModule(self: @This(), module: *std.Build.Module) void {
        module.addObjectFile(self.archive);
        module.addIncludePath(self.prefix.path(module.owner, "include"));
    }
};

pub fn addLibrary(context: rust.Context, options: LibraryOptions) Library {
    const b = context.b;
    const rust_target = rust.targetTriple(context.target.result);
    const build_type = if (context.optimize == .debug) "Debug" else "Release";
    const build_root_abs = std.Io.Dir.cwd().realPathFileAlloc(
        b.graph.io,
        b.root.joinString(b.allocator, "") catch @panic("out of memory"),
        b.allocator,
    ) catch @panic("cannot resolve build root for native_build.cmake");
    const persistent_build_dir = b.pathResolve(&.{
        build_root_abs,
        ".zig-cache",
        "cmake-build",
        options.name,
        rust_target,
        build_type,
    });

    const command = b.addSystemCommand(&.{"sh"});
    command.addFileArg2(context.support_dir.path(b, "cmake-build"), .{});
    command.addArg(options.cmake_exe);
    command.addDirectoryArg2(options.source, .{});
    command.addArg(persistent_build_dir);
    const prefix = command.addOutputDirectoryArg2(options.name, .{});
    command.addDirectoryArg2(context.support_dir, .{});
    command.addFileArg2(.zig_exe, .{});
    command.addArg(rust_target);
    command.addArg(context.target.query.zigTriple(b.allocator) catch @panic("out of memory"));
    command.addArg(build_type);
    command.addArg(switch (context.target.result.os.tag) {
        .macos => "Darwin",
        .ios => "iOS",
        .windows => "Windows",
        .linux => if (context.target.result.abi == .android) "Android" else "Linux",
        else => @panic("unsupported CMake target"),
    });
    command.addArg(switch (context.target.result.cpu.arch) {
        .aarch64 => "aarch64",
        .x86_64 => "x86_64",
        else => @panic("unsupported CMake architecture"),
    });
    command.addArg(if (context.target.query.isNative()) "native" else "cross");
    command.addArg(b.fmt("{d}", .{options.dependencies.len}));
    for (options.dependencies) |dependency| {
        command.step.dependOn(&dependency.build.step);
        command.addDirectoryArg2(dependency.prefix, .{});
    }
    command.addArgs(options.arguments);
    rust.setTargetEnvironment(context, command);

    if (options.track_inputs) {
        trackCmakeSourceLazyPath(b, command, options.source, build_root_abs);
    } else {
        command.has_side_effects = true;
    }

    return .{
        .prefix = prefix,
        .archive = prefix.path(b, b.fmt("lib/{s}", .{options.archive_name})),
        .build = command,
    };
}

fn trackCmakeSourceLazyPath(
    b: *std.Build,
    cmd: *std.Build.Step.Run,
    source: std.Build.LazyPath,
    build_root_abs: []const u8,
) void {
    const dir_abs: ?[]const u8 = switch (source) {
        .src_path => |sp| b.pathResolve(&.{ build_root_abs, sp.sub_path }),
        .cwd_relative => |p| b.pathResolve(&.{p}),
        .relative => |rel| if (rel.base == .cwd) b.pathResolve(&.{rel.sub_path}) else null,
        else => null,
    };
    const root_abs = dir_abs orelse return;
    trackCmakeDirRecursive(b, cmd, root_abs);
}

fn isIgnoredCmakeDir(name: []const u8) bool {
    return std.mem.eql(u8, name, ".git") or
        std.mem.eql(u8, name, ".zig-cache") or
        std.mem.eql(u8, name, "build") or
        std.mem.eql(u8, name, "zig-out") or
        std.mem.eql(u8, name, "target");
}

fn trackCmakeDirRecursive(b: *std.Build, cmd: *std.Build.Step.Run, dir_abs: []const u8) void {
    var dir = std.Io.Dir.openDirAbsolute(b.graph.io, dir_abs, .{ .iterate = true }) catch return;
    defer dir.close(b.graph.io);
    b.dependOnDirectoryContents(b.graph.cwdRelativePath(dir_abs));
    var it = dir.iterate();
    while (it.next(b.graph.io) catch null) |entry| {
        if (entry.kind == .directory) {
            if (isIgnoredCmakeDir(entry.name)) continue;
            trackCmakeDirRecursive(b, cmd, b.pathResolve(&.{ dir_abs, entry.name }));
        } else if (entry.kind == .file) {
            cmd.addFileInput(b.graph.cwdRelativePath(b.pathResolve(&.{ dir_abs, entry.name })));
        }
    }
}
