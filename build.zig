const std = @import("std");
const mojo = @import("native_build/mojo.zig");
const rust = @import("native_build/rust.zig");
const rust_floors = @import("native_build/rust_floors.zig");
const examples = @import("native_build/examples.zig");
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
    const packages_only = b.option(bool, "packages-only", "Skip native Rust backend graph setup when only precompiling .mojoc packages") orelse false;
    const app_filter = mojo.sharedStringOption(b, "app", "App name or 'all' (default: all)") orelse "all";
    const target_filter = mojo.sharedStringOption(b, "target-name", "Target name, group (macos/ios/linux/android/windows), or 'all' (default: all)") orelse "all";
    const lib_filter = mojo.sharedStringOption(b, "library", "Library name or 'all'") orelse "all";
    const want_asgi_links = !packages_only and (mojo.matches(lib_filter, "asgi") or mojo.matches(app_filter, "runnable_program_example"));
    const want_tracing_links = !packages_only and mojo.matches(lib_filter, "effect_tracing");
    const want_sql_links = !packages_only and mojo.matches(lib_filter, "effect_sql");
    const want_otel_links = !packages_only and mojo.matches(lib_filter, "effect_otel");
    const want_identity_links = !packages_only and mojo.matches(lib_filter, "effect_server_identity");
    const want_web_links = !packages_only and mojo.matches(lib_filter, "effect_server_web");

    const asgi_library: mojo.Library = .{
        .name = "asgi",
        .src_dir = "mpkgs/asgi",
        .use_rt_shim = false,
        .abi_consumer = "tests/native/abi_consumer.mojo",
        .abi_header = "include/asgi.h",
        .imports = &.{"effect"},
        .link = if (want_asgi_links) &.{
            .{ .generated = asgi.backendLinks(b, mojo, rust, optimize, target_filter) },
        } else &.{},
        .targets = rust_supported_targets,
    };
    const effect_tracing_library: mojo.Library = .{
        .name = "effect_tracing",
        .src_dir = "mpkgs/effect_tracing",
        .use_rt_shim = false,
        .imports = &.{"effect"},
        .link = if (want_tracing_links) &.{
            .{ .generated = effect_tracing.backendLinks(b, mojo, rust, optimize, target_filter) },
        } else &.{},
        .targets = rust_supported_targets,
    };
    const effect_sql_library: mojo.Library = .{
        .name = "effect_sql",
        .src_dir = "mpkgs/effect_sql",
        .use_rt_shim = false,
        .imports = &.{"effect"},
        .link = if (want_sql_links) &.{
            .{ .generated = effect_sql.backendLinks(b, mojo, rust, optimize, target_filter) },
        } else &.{},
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
        .link = if (want_otel_links) &.{
            .{ .generated = effect_otel.backendLinks(b, mojo, rust, optimize, target_filter) },
        } else &.{},
        .targets = rust_supported_targets,
    };
    const effect_server_identity_library: mojo.Library = .{
        .name = "effect_server_identity",
        .src_dir = "mpkgs/effect_server_identity",
        .use_rt_shim = false,
        .imports = &.{ "effect", "asgi", "effect_sql" },
        .link = if (want_identity_links) &.{
            .{ .generated = effect_server_identity.backendLinks(b, mojo, rust, optimize, target_filter) },
        } else &.{},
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
        .link = if (want_web_links) &.{
            .{ .generated = effect_server_web.backendLinks(b, mojo, rust, optimize, target_filter) },
        } else &.{},
        .targets = rust_supported_targets,
    };
    const want_mer_pkg = mojo.matches(lib_filter, "mer");
    var mer_bundle_install_step: ?*std.Build.Step = null;
    var mer_bundle_lib: ?rust.Library = null;
    const mer_staged: ?rust_floors.StagedMerPackage = if (want_mer_pkg) blk: {
        const rust_ctx = rust.createWithSupport(b, b.graph.host, optimize, b.path("native_build"));
        const mer_bundle = rust.addBundle(rust_ctx, .{
            .name = "mer-runtime-test-bundle",
            .lockfile = "mpkgs/effect_server_web/rust/Cargo.lock",
            .crates = &.{
                .{
                    .package = "asgi-server-core",
                    .crate_name = "asgi_server",
                    .path = "mpkgs/asgi/rust",
                    .features = &.{"otel"},
                },
                .{
                    .package = "effect-tracing-mojo-bridge",
                    .crate_name = "effect_tracing_bridge",
                    .path = "mpkgs/effect_tracing/rust",
                },
                .{
                    .package = "effect-otel-mojo-bridge",
                    .crate_name = "effect_otel_bridge",
                    .path = "mpkgs/effect_otel/rust",
                    .features = &.{"server"},
                },
                .{
                    .package = "effect-sql-mojo-bridge",
                    .crate_name = "effect_sql_bridge",
                    .path = "mpkgs/effect_sql/rust",
                },
                .{
                    .package = "effect-server-identity-mojo-bridge",
                    .crate_name = "effect_server_identity_bridge",
                    .path = "mpkgs/effect_server_identity/rust",
                },
                .{
                    .package = "effect-server-web-mojo-bridge",
                    .crate_name = "effect_server_web_bridge",
                    .path = "mpkgs/effect_server_web/rust",
                    .features = &.{ "identity", "otel", "sqlx-turso", "prometheus" },
                },
            },
            .cargo_args = &.{"--offline"},
        });
        mer_bundle_lib = mer_bundle;
        const opt_dir = if (optimize == .debug) "debug" else "release";
        const install_mer_bundle = b.addInstallFile(
            mer_bundle.archive,
            b.fmt("lib/{s}/libmer_runtime_test_bundle.a", .{opt_dir}),
        );
        mer_bundle_install_step = &install_mer_bundle.step;
        const probed = rust_floors.addProbedRustFloors(b, .{
            .archive = mer_bundle.archive,
            .archive_step = &mer_bundle.build.step,
            .support_dir = b.path("native_build"),
            .workspace_root = b.path("."),
            .target = b.graph.host,
        });
        break :blk rust_floors.stageMerPackageWithNativeFloors(b, "mpkgs/mer/mer", probed);
    } else null;
    const mer_extra_inputs: []const std.Build.LazyPath = if (mer_staged) |s| blk: {
        const arr = b.allocator.alloc(std.Build.LazyPath, 1) catch @panic("OOM");
        arr[0] = s.floors_file;
        break :blk arr;
    } else &.{};

    const mer_library: mojo.Library = .{
        .name = "mer",
        .src_dir = "mpkgs/mer",
        .use_rt_shim = false,
        .imports = &.{
            "effect",
            "asgi",
            "effect_tracing",
            "effect_otel",
            "effect_sql",
            "effect_html",
            "effect_server_identity",
            "effect_server_web",
        },
        .precompile_pkg_dir = if (mer_staged) |s| s.pkg_dir else null,
        .precompile_dep_step = if (mer_staged) |s| s.step else null,
        .precompile_extra_inputs = mer_extra_inputs,
        .package_extra_step = mer_bundle_install_step,
    };
    const apps: []const mojo.App = if (packages_only) &.{} else &.{
        .{
            .name = "runnable_program_example",
            .src_dir = "mpkgs/runnable_program_example",
            .link = &.{
                .{ .static = "asgi" },
                .{ .shared = "effect" },
            },
        },
        server_memory_example.app(b, mojo, rust, target_filter),
    };
    const config: mojo.ProjectConfig = .{
        .rt_shim = "csrc/mojo_rt_shim.c",
        .apps = apps,
        .libs = &.{
            effect_library,
            asgi_library,
            effect_tracing_library,
            effect_sql_library,
            effect_html_library,
            effect_otel_library,
            effect_server_identity_library,
            effect_server_web_library,
            mer_library,
        },
    };
    const configured = mojo.configure(b, config);
    if (mer_bundle_lib) |mb| {
        examples.configure(b, optimize, configured.pkgs, mb);
    }
    if (!packages_only) {
        effect.addPatternBackend(b, mojo, rust);
        asgi.addAsgiBackend(b, mojo, rust, optimize);
        effect_tracing.addTracingBackend(b, mojo, rust, optimize);
        effect_otel.addOtelBackend(b, mojo, rust, optimize);
        effect_sql.addSqlBackend(b, mojo, rust, optimize);
        effect_server_identity.addIdentityBackend(b, mojo, rust, optimize);
        effect_server_web.addWebBackend(b, mojo, rust, optimize);
    }
}
