//! Reusable Zig-cached Vite build orchestrator (`bun run vite build` -> `public/static/` + `manifest.json`).
//!
//! Strictly a build orchestrator — ZERO `.mojo` or `.c` production codegen!
//! Vite owns bundling, minification, content hashing, and `manifest.json`.
//! Mojo consumes `public/static/` + `manifest.json` natively at `comptime` via
//! `effect_server_web.EmbeddedViteAssets` + `crates/mandrill_comptime` (`--interpreter-libs`)
//! and embeds the asset bytes directly into `.rodata` with `global_constant()`.
const std = @import("std");

pub const ViteBuildOptions = struct {
    /// Directory containing `package.json`, `vite.config.*`, and frontend source assets.
    client_dir: []const u8 = "client",
    /// Subdirectory under `client_dir` containing source assets (CSS/JS/TS/etc.).
    assets_subdir: []const u8 = "assets",
    /// Output manifest path relative to the Zig build root (checked for presence).
    manifest_rel: []const u8 = "public/static/manifest.json",
    /// Package manager / runner executable (`bun` by default).
    bun_exe: []const u8 = "bun",
    /// Cached stamp output filename (override when multiple Vite builds live in one root build.zig).
    stamp_name: []const u8 = "vite-assets.ok",
};

pub const ViteBuild = struct {
    run: *std.Build.Step.Run,
    /// Cached stamp file containing the exact built Vite `manifest.json` bytes.
    /// Pass to `mojo_cmd.addFileInput(vite.stamp)` to wire both build-graph ordering
    /// and automatic content-hash invalidation whenever Vite assets change.
    stamp: std.Build.LazyPath,
};

/// Add a Zig-cached Vite build step that skips `bun install && bun run build` (0ms)
/// whenever `package.json`, lockfiles, `vite.config.*`, and frontend source files are unchanged.
pub fn addCachedViteBuild(b: *std.Build, options: ViteBuildOptions) ViteBuild {
    const build_root_abs = std.Io.Dir.cwd().realPathFileAlloc(
        b.graph.io,
        b.root.joinString(b.allocator, "") catch @panic("out of memory"),
        b.allocator,
    ) catch @panic("cannot resolve build root for native_build.vite_assets");
    const client_abs = b.pathResolve(&.{ build_root_abs, options.client_dir });
    const manifest_abs = b.pathResolve(&.{ build_root_abs, options.manifest_rel });
    const manifest_from_client = std.fs.path.relativeAlloc(
        b.allocator,
        build_root_abs,
        &b.graph.environ_map,
        client_abs,
        manifest_abs,
    ) catch @panic("out of memory");

    const cmd = b.addSystemCommand(&.{
        "sh",
        "-c",
        "bun_bin=\"$1\"; manifest=\"$2\"; stamp=\"$3\"; " ++
            "if [ ! -d node_modules ]; then \"$bun_bin\" install; fi; " ++
            "\"$bun_bin\" --bun ./node_modules/.bin/vite build && cp -f \"$manifest\" \"$stamp\"",
        "_",
        options.bun_exe,
        manifest_from_client,
    });
    cmd.setCwd(b.path(options.client_dir));
    const stamp = cmd.addOutputFileArg(options.stamp_name);

    // Track root config & lockfiles inside `client_dir`.
    for ([_][]const u8{
        "package.json",
        "bun.lock",
        "bun.lockb",
        "vite.config.ts",
        "vite.config.mts",
        "vite.config.js",
        "vite.config.mjs",
    }) |cfg_name| {
        const rel = b.pathJoin(&.{ options.client_dir, cfg_name });
        if (b.root.access(b.graph.io, rel, .{})) |_| {
            cmd.addFileInput(b.path(rel));
        } else |_| {}
    }

    // If `public/static/manifest.json` is missing (e.g. after `clean`), force Vite to run.
    // Do NOT register `manifest_rel` as a `FileInput` of the Vite command itself because Vite
    // rewrites `manifest.json` during execution, which would self-invalidate the Zig Run cache.
    if (b.root.access(b.graph.io, options.manifest_rel, .{})) |_| {} else |_| {
        cmd.has_side_effects = true;
    }

    // Recursively track all frontend source files inside `<client_dir>/<assets_subdir>` and `<client_dir>/src`.
    const assets_rel = b.pathJoin(&.{ options.client_dir, options.assets_subdir });
    trackClientDirRecursive(b, cmd, assets_rel);
    if (!std.mem.eql(u8, options.assets_subdir, "src")) {
        const src_rel = b.pathJoin(&.{ options.client_dir, "src" });
        trackClientDirRecursive(b, cmd, src_rel);
    }
    return .{
        .run = cmd,
        .stamp = stamp,
    };
}

fn trackClientDirRecursive(b: *std.Build, cmd: *std.Build.Step.Run, sub_path: []const u8) void {
    var dir = b.root.openDir(b.graph.io, sub_path, .{ .iterate = true }) catch return;
    defer dir.close(b.graph.io);
    b.dependOnDirectoryContents(b.path(sub_path));
    var it = dir.iterate();
    while (it.next(b.graph.io) catch null) |entry| {
        if (entry.kind == .directory) {
            if (std.mem.eql(u8, entry.name, "node_modules") or std.mem.eql(u8, entry.name, ".git")) continue;
            trackClientDirRecursive(b, cmd, b.pathJoin(&.{ sub_path, entry.name }));
        } else if (entry.kind == .file) {
            cmd.addFileInput(b.path(b.pathJoin(&.{ sub_path, entry.name })));
        }
    }
}
