//! Unified Zig build for the Full-Stack Cafe Reference Application (`examples/full_stack_cafe/`).
//!
//! Composes ALL 9 active Mojo Effect packages (`dist/mojo/*.mojoc`, including `@mpkgs/mer`), embeds Vite-built
//! static assets from `public/static/` via `native_build.vite_assets`, and links ONE
//! deduplicated Rust staticlib bundle combining all 6 Rust bridges plus the executable-root
//! `asgi-rust-program-allocator` (`aws-lc-allocator`) `#[global_allocator]` shim.
const std = @import("std");
const native_build = @import("native_build");

pub fn build(b: *std.Build) void {
    const optimize = b.standardOptimizeOption(.{});
    const mojo = b.option([]const u8, "mojo", "Mojo compiler executable") orelse "mojo";
    const os = b.graph.host.result.os.tag;
    const mojo_opt = if (optimize == .debug) "-O0" else "-O3";
    const mojo_threads = native_build.mojo.resolveMojoThreads(b, native_build.mojo.default_mojo_threads);

    // 0. Zig-cached Vite build step (`zig build assets`): skips `bun install && bun run build`
    //    when `client/package.json`, lockfiles, `vite.config.*`, and `client/assets/**` are unchanged.
    const vite_build = native_build.vite_assets.addCachedViteBuild(b, .{});
    const assets_step = b.step("assets", "Incrementally build Vite CSS/JS static assets into public/static/");
    assets_step.dependOn(&vite_build.step);

    // 1. Single deduplicated Rust staticlib bundle combining all 6 native bridges plus
    //    the executable-root `asgi-rust-program-allocator` (`aws-lc-allocator`) shim.
    //    Guarantees zero duplicate Rust `std` symbols, ONE consumer-funded `#[global_allocator]`,
    //    and exact shared `TypeId` across hooks!
    const rust = native_build.rust;
    const support_dir = b.dependency("native_build", .{}).path(".");
    const rust_ctx = rust.createWithSupport(b, b.graph.host, optimize, support_dir);
    const bundle = rust.addBundle(rust_ctx, .{
        .name = "full-stack-cafe-bundle",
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
            .{
                .package = "asgi-rust-program-allocator",
                .crate_name = "asgi_rust_program_allocator",
                .path = "../../mpkgs/asgi/rust_program_allocator",
                .features = &.{"aws-lc-allocator"},
            },
        },
        .cargo_args = &.{"--offline"},
    });

    // 2. Embed Vite-built `public/static/` assets + `manifest.json` into cached `.rodata` `.o`
    //    and emit compile-time `vite_manifest.mojo` (`asset_url["assets/..."]()`).
    const vite_assets = native_build.vite_assets.addEmbeddedViteAssets(b, .{
        .public_static_dir = "public/static",
        .manifest_filename = "manifest.json",
        .url_prefix = "/static/",
        .symbol_name = "cafe_vite_asset_lookup",
        .manifest_module_name = "vite_manifest.mojo",
    });

    // 3. Pure-Mojo i18n: CafeI18n catalog & translations live 100% in Mojo (`i18n/`),
    //    with ZERO Zig codegen or Zig-synthesized C .rodata shims.

    // 4. Compile Mojo application object importing ALL 9 precompiled `.mojoc` packages (including `mer.mojoc`).
    const dist_mojo_dir = absolutePath(b, "../../dist/mojo");
    const examples_dir = absolutePath(b, "..");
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
        examples_dir,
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
    // Automatically track every `.mojo` file across root & modular subfolders
    // (`app/`, `budget/`, `database/`, `env/`, `pages/`, `schemas/`, `wiring/`).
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
    const app_obj = mojo_cmd.addOutputFileArg("full_stack_cafe.o");

    // 5. Link `full_stack_cafe.o` + cached `.rodata` `.o` objects + unified Rust staticlib bundle.
    const cc = b.addSystemCommand(&.{ b.graph.zig_exe, "cc" });
    if (vite_assets.fail_step) |fail| {
        cc.step.dependOn(fail);
    }
    cc.addFileArg(app_obj);
    cc.addFileArg(vite_assets.object_file);
    cc.addFileArg(bundle.archive);
    native_build.mojo.addMojoRuntimeLinkFlagsEx(b, cc, os, &.{ "Security", "CoreFoundation" });
    cc.addArg("-o");
    const bin = cc.addOutputFileArg("full_stack_cafe");
    const install = b.addInstallBinFile(bin, "full_stack_cafe");

    b.getInstallStep().dependOn(&install.step);

    const generated_step = b.step("generated", "Install generated Vite manifest module into zig-out/generated/ for IDE/LSP");
    if (vite_assets.fail_step == null) {
        const install_manifest = b.addInstallFile(vite_assets.manifest_mojo, "generated/vite_manifest.mojo");
        generated_step.dependOn(&install_manifest.step);
        b.getInstallStep().dependOn(&install_manifest.step);
    }

    const check_step = b.step("check", "Compile Mojo full_stack_cafe object without linking");
    check_step.dependOn(&mojo_cmd.step);
    check_step.dependOn(generated_step);

    const bundle_step = b.step("rust-bundle", "Build the unified 7-crate Rust staticlib bundle");
    bundle_step.dependOn(&bundle.build.step);
}

fn absolutePath(b: *std.Build, path: []const u8) []const u8 {
    const root = std.Io.Dir.cwd().realPathFileAlloc(
        b.graph.io,
        b.root.joinString(b.allocator, "") catch @panic("OOM"),
        b.allocator,
    ) catch @panic("cannot resolve full_stack_cafe build root");
    return b.pathResolve(&.{ root, path });
}
