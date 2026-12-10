const std = @import("std");
const mojo = @import("native_build/mojo.zig");
const rust = @import("native_build/rust.zig");
const asgi = @import("mpkgs/asgi/build.zig");
const effect = @import("mpkgs/effect/build.zig");
const effect_server_memory = @import("mpkgs/effect_server_memory/build.zig");

const effect_library: mojo.Library = .{
    .name = "effect",
    .src_dir = "mpkgs/effect",
    .use_rt_shim = false,
    .abi_consumer = "tests/native/abi_consumer.mojo",
    .abi_header = "include/effect.h",
};

const asgi_supported_targets: []const []const u8 = &.{
    "macos-arm64",
    "macos-x86_64",
    "linux-aarch64",
    "linux-x86_64",
    "android-aarch64",
    "android-x86_64",
    "windows-aarch64",
    "windows-x86_64",
};

pub fn build(b: *std.Build) void {
    const optimize = b.standardOptimizeOption(.{});
    const asgi_library: mojo.Library = .{
        .name = "asgi",
        .src_dir = "mpkgs/asgi",
        .use_rt_shim = false,
        .abi_consumer = "tests/native/abi_consumer.mojo",
        .abi_header = "include/asgi.h",
        .imports = &.{"effect"},
        .link = &.{
            .{ .generated = asgi.backendLinks(b, mojo, rust, optimize) },
        },
        .targets = asgi_supported_targets,
    };
    const config: mojo.ProjectConfig = .{
        .rt_shim = "csrc/mojo_rt_shim.c",
        .apps = &.{
            .{
                .name = "runnable_program_example",
                .src_dir = "mpkgs/runnable_program_example",
                .link = &.{
                    .{ .static = "asgi" },
                    .{ .shared = "effect" },
                },
            },
            effect_server_memory.app(b, mojo, rust),
        },
        .libs = &.{
            effect_library,
            asgi_library,
        },
    };
    mojo.configure(b, config);
    effect.addPatternBackend(b, mojo, rust);
    asgi.addAsgiBackend(b, mojo, rust, optimize);
}
