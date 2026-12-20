const std = @import("std");
const mojo = @import("native_build/mojo.zig");
const rust = @import("native_build/rust.zig");
const examples = @import("native_build/examples.zig");
const asgi = @import("mpkgs/asgi/build.zig");
const effect = @import("mpkgs/effect/build.zig");
const effect_tracing = @import("mpkgs/effect_tracing/build.zig");
const effect_otel = @import("mpkgs/effect_otel/build.zig");
const effect_sql = @import("mpkgs/effect_sql/build.zig");
const effect_server_identity = @import("mpkgs/effect_server_identity/build.zig");
const effect_server_web = @import("mpkgs/effect_server_web/build.zig");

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
    const target_filter = mojo.sharedStringOption(b, "target-name", "Target name, group (macos/ios/linux/android/windows), or 'all' (default: all)") orelse "all";
    const lib_filter = mojo.sharedStringOption(b, "library", "Library name or 'all'") orelse "all";
    const want_asgi_links = !packages_only and mojo.matches(lib_filter, "asgi");
    const want_tracing_links = !packages_only and mojo.matches(lib_filter, "effect_tracing");
    const want_sql_links = !packages_only and mojo.matches(lib_filter, "effect_sql");
    const want_otel_links = !packages_only and mojo.matches(lib_filter, "effect_otel");
    const want_identity_links = !packages_only and mojo.matches(lib_filter, "effect_server_identity");
    const want_web_links = !packages_only and mojo.matches(lib_filter, "effect_server_web");

    const host_rust_ctx = rust.createWithSupport(b, b.graph.host, optimize, b.path("native_build"));

    // Host-only Mojo 1.3.0 `--interpreter-libs` compiler plugin (`libmandrill_comptime_v1.{dylib,so}`).
    // NEVER linked into shipping target binaries!
    const comptime_plugin = rust.addWorkspacePackage(host_rust_ctx, .{
        .name = "mandrill-comptime",
        .package = "mandrill-comptime",
        .crate_name = "mandrill_comptime_v1",
        .package_dir = "crates/mandrill_comptime",
        .kind = .cdylib,
        .cargo_args = &.{"--offline"},
    });
    const install_comptime_plugin = b.addInstallFile(
        comptime_plugin.archive,
        b.fmt("lib/{s}", .{comptime_plugin.filename}),
    );
    const comptime_plugin_step = b.step(
        "comptime-plugin",
        "Build and install host-only mandrill_comptime compiler plugin",
    );
    comptime_plugin_step.dependOn(&install_comptime_plugin.step);
    const comptime_plugin_libs = [_]std.Build.LazyPath{comptime_plugin.archive};

    // Language-neutral prebuilt Rust Effect<A, E, R> server runtime (`crates/mandrill_runtime`)
    // packaged for SBCL + Coalton (`cffi`) and other native hosts with 0s Rust compile in App DEV/CI.
    const mandrill_runtime_cdylib = rust.addWorkspacePackage(host_rust_ctx, .{
        .name = "mandrill-runtime-cdylib",
        .package = "mandrill-runtime",
        .crate_name = "mandrill_runtime",
        .package_dir = "crates/mandrill_runtime",
        .kind = .cdylib,
        .cargo_args = &.{"--offline"},
    });
    const mandrill_runtime_staticlib = rust.addWorkspacePackage(host_rust_ctx, .{
        .name = "mandrill-runtime-staticlib",
        .package = "mandrill-runtime",
        .crate_name = "mandrill_runtime",
        .package_dir = "crates/mandrill_runtime",
        .kind = .staticlib,
        .cargo_args = &.{"--offline"},
    });
    const install_runtime_cdylib = b.addInstallFile(
        mandrill_runtime_cdylib.archive,
        b.fmt("lib/{s}", .{mandrill_runtime_cdylib.filename}),
    );
    const install_runtime_staticlib = b.addInstallFile(
        mandrill_runtime_staticlib.archive,
        b.fmt("lib/{s}", .{mandrill_runtime_staticlib.filename}),
    );
    const install_runtime_header = b.addInstallFile(
        b.path("crates/mandrill_runtime/include/mandrill_runtime.h"),
        "include/mandrill_runtime.h",
    );
    const runtime_prebuilt_step = b.step(
        "runtime-prebuilt",
        "Build and install prebuilt libmandrill_runtime.{dylib,so,a}, mandrill_runtime.h, and libmandrill_comptime_v1",
    );
    runtime_prebuilt_step.dependOn(&install_runtime_cdylib.step);
    runtime_prebuilt_step.dependOn(&install_runtime_staticlib.step);
    runtime_prebuilt_step.dependOn(&install_runtime_header.step);
    runtime_prebuilt_step.dependOn(&install_comptime_plugin.step);

    // Pure build orchestrator step for standalone SBCL + Coalton `save-lisp-and-die` apps
    // (invokes `sbcl` directly on `examples_cl/<app>/build.lisp`; zero Zig codegen!).
    const cl_app_name = b.option(
        []const u8,
        "app",
        "Common Lisp example app name under examples_cl/ for `zig build cl-app -Dapp=<name>` (default: mer_hello)",
    ) orelse "mer_hello";
    const cl_app_cmd = b.addSystemCommand(&.{
        "sbcl",
        "--non-interactive",
        "--load",
        b.fmt("examples_cl/{s}/build.lisp", .{cl_app_name}),
    });
    cl_app_cmd.step.dependOn(runtime_prebuilt_step);
    const cl_app_step = b.step(
        "cl-app",
        "Build standalone SBCL + Coalton binary via examples_cl/<app>/build.lisp (requires -Dapp=<name>)",
    );
    cl_app_step.dependOn(&cl_app_cmd.step);

    // Unified workspace staticlib (`crates/mojo_effect_bundle`, `--features full`) shared across
    // `effect_server_web` tests, `mer` tests, `mer-hello`, and `mer-cms`.
    const opt_dir = if (optimize == .debug) "debug" else "release";
    const mer_bundle = rust.addWorkspacePackage(host_rust_ctx, .{
        .name = "mojo-effect-bundle-full",
        .package = "mojo-effect-bundle",
        .crate_name = "mojo_effect_bundle",
        .package_dir = "crates/mojo_effect_bundle",
        .no_default_features = true,
        .features = &.{"full"},
        .cargo_args = &.{"--offline"},
    });
    const install_mer_bundle = b.addInstallFile(
        mer_bundle.archive,
        b.fmt("lib/{s}/{s}", .{ opt_dir, mer_bundle.filename }),
    );
    const mer_bundle_step = b.step(
        "mojo-effect-bundle",
        "Build and install unified full libmojo_effect_bundle.a static archive",
    );
    mer_bundle_step.dependOn(&install_mer_bundle.step);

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
        .interpreter_libs = &comptime_plugin_libs,
        .package_extra_step = &install_comptime_plugin.step,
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
        .interpreter_libs = &comptime_plugin_libs,
        .package_extra_step = &install_comptime_plugin.step,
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
        .interpreter_libs = &comptime_plugin_libs,
        .package_extra_step = &install_comptime_plugin.step,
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
        .interpreter_libs = &comptime_plugin_libs,
        .package_extra_step = &install_comptime_plugin.step,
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
        .interpreter_libs = &comptime_plugin_libs,
        .package_extra_step = &install_comptime_plugin.step,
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
        .interpreter_libs = &comptime_plugin_libs,
        .package_extra_step = &install_mer_bundle.step,
    };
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
        .interpreter_libs = &comptime_plugin_libs,
        .package_extra_step = &install_mer_bundle.step,
    };
    const config: mojo.ProjectConfig = .{
        .rt_shim = "csrc/mojo_rt_shim.c",
        .apps = &.{},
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
    if (mojo.matches(lib_filter, "mer") or mojo.matches(lib_filter, "effect_server_web")) {
        configured.pkgs_step.dependOn(&install_comptime_plugin.step);
    }
    examples.configure(b, optimize, configured.pkgs, comptime_plugin, mer_bundle);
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
