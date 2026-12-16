//! Unified Zig build for the SQL-Persisted Hybrid Traversal CMS (`examples/mer_traversal_cms/`).
//!
//! Builds Vite `@ui-sdk/web` assets (`zig build assets`), embeds `public/static/` into cached
//! `.rodata` (`cms_vite_asset_lookup` + compile-time `vite_manifest.mojo`), imports all 9
//! precompiled `.mojoc` packages from `../../dist/mojo/`, tracks `cms/*.mojo`, and links the
//! shared 6-crate Rust staticlib bundle reusing `../../mpkgs/effect_server_web/rust/Cargo.lock`.
const std = @import("std");
const native_build = @import("native_build");

pub fn build(b: *std.Build) void {
    const optimize = b.standardOptimizeOption(.{});
    const mojo = b.option([]const u8, "mojo", "Mojo compiler executable") orelse "mojo";
    const use_dist_bundle = b.option(
        bool,
        "use-dist-bundle",
        "Reuse ../../dist/lib/debug/libmer_runtime_test_bundle.a built by root `pixi run package` (Debug only)",
    ) orelse false;
    const reuse_dist_bundle = use_dist_bundle and optimize == .debug;
    const os = b.graph.host.result.os.tag;
    const mojo_opt = if (optimize == .debug) "-O0" else "-O3";
    const mojo_threads = native_build.mojo.resolveMojoThreads(b, "4");

    // 0. Zig-cached Vite build step (`zig build assets`): skips `bun install && bun run build`
    //    when `client/package.json`, lockfiles, `vite.config.*`, and `client/assets/**` are unchanged.
    const vite_build = native_build.vite_assets.addCachedViteBuild(b, .{});
    const assets_step = b.step("assets", "Incrementally build Vite CSS/JS static assets into public/static/");
    assets_step.dependOn(&vite_build.step);

    // 1. Shared deduplicated 6-crate Rust staticlib bundle matching `mpkgs/mer/build.zig`
    //    (reuses `../../dist/lib/debug/libmer_runtime_test_bundle.a` when `-Duse-dist-bundle=true`
    //    in Debug mode to avoid rebuilding the same archive across subprojects).
    const rust = native_build.rust;
    const local_bundle: ?rust.Library = if (reuse_dist_bundle) null else blk: {
        const support_dir = b.dependency("native_build", .{}).path(".");
        const rust_ctx = rust.createWithSupport(b, b.graph.host, optimize, support_dir);
        break :blk rust.addBundle(rust_ctx, .{
            .name = "mer-runtime-test-bundle",
            .lockfile = "../../mpkgs/effect_server_web/rust/Cargo.lock",
            .crates = &.{
                .{
                    .package = "asgi-server-core",
                    .crate_name = "asgi_server",
                    .path = "../../mpkgs/asgi/rust",
                    .features = &.{"otel"},
                },
                .{
                    .package = "effect-tracing-mojo-bridge",
                    .crate_name = "effect_tracing_bridge",
                    .path = "../../mpkgs/effect_tracing/rust",
                },
                .{
                    .package = "effect-otel-mojo-bridge",
                    .crate_name = "effect_otel_bridge",
                    .path = "../../mpkgs/effect_otel/rust",
                    .features = &.{"server"},
                },
                .{
                    .package = "effect-sql-mojo-bridge",
                    .crate_name = "effect_sql_bridge",
                    .path = "../../mpkgs/effect_sql/rust",
                },
                .{
                    .package = "effect-server-identity-mojo-bridge",
                    .crate_name = "effect_server_identity_bridge",
                    .path = "../../mpkgs/effect_server_identity/rust",
                },
                .{
                    .package = "effect-server-web-mojo-bridge",
                    .crate_name = "effect_server_web_bridge",
                    .path = "../../mpkgs/effect_server_web/rust",
                    .features = &.{ "identity", "otel", "sqlx-turso", "prometheus" },
                },
            },
            .cargo_args = &.{"--offline"},
        });
    };
    const bundle_archive: std.Build.LazyPath = if (local_bundle) |lb|
        lb.archive
    else
        b.graph.cwdRelativePath(absolutePath(b, "../../dist/lib/debug/libmer_runtime_test_bundle.a"));

    // 2. Embed Vite-built `public/static/` assets + `manifest.json` into cached `.rodata` `.o`
    //    and emit compile-time `vite_manifest.mojo` (`asset_url["assets/..."]()`).
    const vite_assets = native_build.vite_assets.addEmbeddedViteAssets(b, .{
        .public_static_dir = "public/static",
        .manifest_filename = "manifest.json",
        .url_prefix = "/static/",
        .symbol_name = "cms_vite_asset_lookup",
        .manifest_module_name = "vite_manifest.mojo",
    });

    // 3. Compile `main.mojo` + `cms/*.mojo` importing all 9 precompiled `.mojoc` packages.
    const dist_mojo_dir = absolutePath(b, "../../dist/mojo");
    const app_root_dir = absolutePath(b, ".");
    const dep_mojocs = [_][]const u8{
        absolutePath(b, "../../dist/mojo/effect.mojoc"),
        absolutePath(b, "../../dist/mojo/asgi.mojoc"),
        absolutePath(b, "../../dist/mojo/effect_tracing.mojoc"),
        absolutePath(b, "../../dist/mojo/effect_otel.mojoc"),
        absolutePath(b, "../../dist/mojo/effect_sql.mojoc"),
        absolutePath(b, "../../dist/mojo/effect_server_identity.mojoc"),
        absolutePath(b, "../../dist/mojo/effect_html.mojoc"),
        absolutePath(b, "../../dist/mojo/effect_server_web.mojoc"),
        absolutePath(b, "../../dist/mojo/mer.mojoc"),
    };

    const mojo_cmd = b.addSystemCommand(&.{
        mojo,
        "build",
        "--target-accelerator",
        "none",
        "--num-threads",
        mojo_threads,
        mojo_opt,
        "--emit",
        "object",
        "-I",
        dist_mojo_dir,
        "-I",
        app_root_dir,
    });
    mojo_cmd.setCwd(b.path("."));
    if (vite_assets.fail_step) |fail| {
        mojo_cmd.step.dependOn(fail);
    }
    mojo_cmd.addArg("-I");
    mojo_cmd.addDirectoryArg(vite_assets.mojo_include_dir);
    mojo_cmd.addFileInput(vite_assets.manifest_mojo);
    for (dep_mojocs) |dep| {
        mojo_cmd.addFileInput(b.graph.cwdRelativePath(dep));
    }
    native_build.mojo.trackMojoDir(b, mojo_cmd, ".", .{
        .ignore_dirs = &.{
            ".zig-cache",
            "zig-out",
            ".pixi",
            "tests",
            "client",
            "public",
            "node_modules",
            ".git",
            "target",
        },
        .track_root_dir = true,
    });
    mojo_cmd.addFileArg(b.path("main.mojo"));
    mojo_cmd.addArg("-o");
    const app_obj = mojo_cmd.addOutputFileArg("mer_traversal_cms.o");

    // 4. Link `mer_traversal_cms.o` + embedded Vite `.rodata` + shared Rust staticlib bundle.
    const cc = b.addSystemCommand(&.{ b.graph.zig_exe, "cc" });
    if (vite_assets.fail_step) |fail| {
        cc.step.dependOn(fail);
    }
    cc.addFileArg(app_obj);
    cc.addFileArg(vite_assets.object_file);
    cc.addFileArg(bundle_archive);
    native_build.mojo.addMojoRuntimeLinkFlagsEx(b, cc, os, &.{ "Security", "CoreFoundation" });
    cc.addArg("-o");
    const bin = cc.addOutputFileArg("mer_traversal_cms");
    const install = b.addInstallBinFile(bin, "mer_traversal_cms");

    b.getInstallStep().dependOn(&install.step);

    const generated_step = b.step("generated", "Install generated Mojo manifest module into zig-out/generated/ for IDE/LSP");
    if (vite_assets.fail_step == null) {
        const install_manifest = b.addInstallFile(vite_assets.manifest_mojo, "generated/vite_manifest.mojo");
        generated_step.dependOn(&install_manifest.step);
        b.getInstallStep().dependOn(&install_manifest.step);
    }

    const check_step = b.step("check", "Compile Mojo mer_traversal_cms object without linking");
    check_step.dependOn(&mojo_cmd.step);
    check_step.dependOn(generated_step);

    const bundle_step = b.step("rust-bundle", "Build the shared 6-crate Rust staticlib bundle");
    if (local_bundle) |lb| {
        bundle_step.dependOn(&lb.build.step);
    }
}

fn absolutePath(b: *std.Build, path: []const u8) []const u8 {
    const root = std.Io.Dir.cwd().realPathFileAlloc(
        b.graph.io,
        b.root.joinString(b.allocator, "") catch @panic("OOM"),
        b.allocator,
    ) catch @panic("cannot resolve mer_traversal_cms build root");
    return b.pathResolve(&.{ root, path });
}
