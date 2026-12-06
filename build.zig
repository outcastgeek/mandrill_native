const std = @import("std");
const mojo = @import("native_build/mojo.zig");
const rust = @import("native_build/rust.zig");
const effect = @import("mpkgs/effect/build.zig");
const effect_server_memory = @import("mpkgs/effect_server_memory/build.zig");

const effect_library: mojo.Library = .{
    .name = "effect",
    .src_dir = "mpkgs/effect",
    .use_rt_shim = false,
    .abi_consumer = "tests/native/abi_consumer.mojo",
    .abi_header = "include/effect.h",
};

pub fn build(b: *std.Build) void {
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
            .{ .name = "asgi", .src_dir = "mpkgs/asgi" },
            effect_library,
        },
    };
    mojo.configure(b, config);
    effect.addPatternBackend(b, mojo, rust);
}
