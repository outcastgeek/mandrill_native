const std = @import("std");
const mojo = @import("native_build/mojo.zig");
const rust = @import("native_build/rust.zig");
const asgi = @import("mpkgs/asgi/build.zig");
const effect = @import("mpkgs/effect/build.zig");
const effect_tracing = @import("mpkgs/effect_tracing/build.zig");
const effect_otel = @import("mpkgs/effect_otel/build.zig");
const effect_sql = @import("mpkgs/effect_sql/build.zig");
const effect_server_identity = @import("mpkgs/effect_server_identity/build.zig");
const effect_server_web = @import("mpkgs/effect_server_web/build.zig");
const server_memory_example = @import("mpkgs/server_memory_example/build.zig");

const effect_library: mojo.Library = .{
    .name = "effect",
    .src_dir = "mpkgs/effect",
    .use_rt_shim = false,
    .abi_consumer = "tests/native/abi_consumer.mojo",
    .abi_header = "include/effect.h",
};

const rust_supported_targets: []const []const u8 = &.{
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
        .targets = rust_supported_targets,
    };
    const effect_tracing_library: mojo.Library = .{
        .name = "effect_tracing",
        .src_dir = "mpkgs/effect_tracing",
        .use_rt_shim = false,
        .imports = &.{"effect"},
        .link = &.{
            .{ .generated = effect_tracing.backendLinks(b, mojo, rust, optimize) },
        },
        .targets = rust_supported_targets,
    };
    const effect_sql_library: mojo.Library = .{
        .name = "effect_sql",
        .src_dir = "mpkgs/effect_sql",
        .use_rt_shim = false,
        .imports = &.{"effect"},
        .link = &.{
            .{ .generated = effect_sql.backendLinks(b, mojo, rust, optimize) },
        },
        .targets = rust_supported_targets,
    };
    const effect_html_library: mojo.Library = .{
        .name = "effect_html",
        .src_dir = "mpkgs/effect_html",
        .use_rt_shim = false,
        .imports = &.{ "effect", "asgi" },
    };
    const effect_otel_library: mojo.Library = .{
        .name = "effect_otel",
        .src_dir = "mpkgs/effect_otel",
        .use_rt_shim = false,
        .imports = &.{ "effect", "effect_tracing", "asgi" },
        .link = &.{
            .{ .generated = effect_otel.backendLinks(b, mojo, rust, optimize) },
        },
        .targets = rust_supported_targets,
    };
    const effect_server_identity_library: mojo.Library = .{
        .name = "effect_server_identity",
        .src_dir = "mpkgs/effect_server_identity",
        .use_rt_shim = false,
        .imports = &.{ "effect", "asgi", "effect_sql" },
        .link = &.{
            .{ .generated = effect_server_identity.backendLinks(b, mojo, rust, optimize) },
        },
        .targets = rust_supported_targets,
    };
    const effect_server_web_library: mojo.Library = .{
        .name = "effect_server_web",
        .src_dir = "mpkgs/effect_server_web",
        .use_rt_shim = false,
        .imports = &.{
            "effect",
            "asgi",
            "effect_tracing",
            "effect_otel",
            "effect_sql",
            "effect_server_identity",
            "effect_html",
        },
        .link = &.{
            .{ .generated = effect_server_web.backendLinks(b, mojo, rust, optimize) },
        },
        .targets = rust_supported_targets,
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
            server_memory_example.app(b, mojo, rust),
        },
        .libs = &.{
            effect_library,
            asgi_library,
            effect_tracing_library,
            effect_sql_library,
            effect_html_library,
            effect_otel_library,
            effect_server_identity_library,
            effect_server_web_library,
        },
    };
    mojo.configure(b, config);
    effect.addPatternBackend(b, mojo, rust);
    asgi.addAsgiBackend(b, mojo, rust, optimize);
    effect_tracing.addTracingBackend(b, mojo, rust, optimize);
    effect_otel.addOtelBackend(b, mojo, rust, optimize);
    effect_sql.addSqlBackend(b, mojo, rust, optimize);
    effect_server_identity.addIdentityBackend(b, mojo, rust, optimize);
    effect_server_web.addWebBackend(b, mojo, rust, optimize);
}
