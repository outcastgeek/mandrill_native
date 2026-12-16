//! Reusable Zig compile-time embedder for Vite-built static assets (`public/static/` + `manifest.json`).
//!
//! Does NOT reinvent Vite: Vite owns bundling, minification, content hashing, and `manifest.json`.
//! This helper is the Zig/Mojo equivalent of Go's `//go:embed public/static` + `ServeEmbeddedViteContent`:
//!   1. Reads Vite's `manifest.json` and embeds every built file verbatim into `.rodata` C bytes.
//!   2. Maps BOTH Vite's hashed output paths (`/static/css/styles.<hash>.css`, immutable) AND
//!      Vite's manifest source paths (`/static/assets/styles/cafe.css`, logical fallback) + entry names.
//!   3. Rejects directory traversal (`..`) and directory requests cleanly (`NoDirFS`).
//!   4. Generates a `vite_manifest.mojo` module with compile-time checked `asset_url["..."]()`.
const std = @import("std");

pub const Options = struct {
    /// Directory containing Vite's build output (relative to consumer build root).
    public_static_dir: []const u8 = "public/static",
    /// Relative path to Vite's manifest file inside `public_static_dir`.
    manifest_filename: []const u8 = "manifest.json",
    /// Public HTTP URL prefix (must start and end with '/').
    url_prefix: []const u8 = "/static/",
    /// Exported C lookup symbol name consumed by `effect_server_web.EmbeddedViteAssets[Symbol]`.
    symbol_name: []const u8 = "effect_web_vite_asset_lookup",
    /// Generated Mojo manifest module filename inside `mojo_include_dir`.
    manifest_module_name: []const u8 = "vite_manifest.mojo",
};

pub const EmbeddedViteAssets = struct {
    /// Generated C source embedding Vite's built files in `.rodata` + lookup function.
    c_source: std.Build.LazyPath,
    /// Pre-compiled cached `.o` object file of `c_source` (link directly to avoid re-parsing `.rodata` C arrays).
    object_file: std.Build.LazyPath,
    /// Directory containing generated `vite_manifest.mojo` (pass to `mojo build -I`).
    mojo_include_dir: std.Build.LazyPath,
    /// Direct path to generated `vite_manifest.mojo` for explicit file-input tracking.
    manifest_mojo: std.Build.LazyPath,
    /// Optional failure step when `public/static/manifest.json` has not been built by Vite yet.
    fail_step: ?*std.Build.Step = null,
};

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

/// Add a Zig-cached Vite build step that skips `bun install && bun run build` (0ms)
/// whenever `package.json`, lockfiles, `vite.config.*`, and `assets/**` are unchanged.
pub fn addCachedViteBuild(b: *std.Build, options: ViteBuildOptions) *std.Build.Step.Run {
    const cmd = b.addSystemCommand(&.{
        "sh",
        "-c",
        "bun_bin=\"$1\"; stamp=\"$2\"; " ++
            "if [ ! -d node_modules ]; then \"$bun_bin\" install; fi; " ++
            "\"$bun_bin\" --bun ./node_modules/.bin/vite build && printf 'ok\\n' > \"$stamp\"",
        "_",
        options.bun_exe,
    });
    cmd.setCwd(b.path(options.client_dir));
    _ = cmd.addOutputFileArg(options.stamp_name);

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
    // (`addEmbeddedViteAssets` tracks `public/static` at configure time so wiping it triggers reconfigure.)
    if (b.root.access(b.graph.io, options.manifest_rel, .{})) |_| {} else |_| {
        cmd.has_side_effects = true;
    }

    // Recursively track all source files inside `<client_dir>/<assets_subdir>`.
    const assets_rel = b.pathJoin(&.{ options.client_dir, options.assets_subdir });
    trackClientDirRecursive(b, cmd, assets_rel);
    return cmd;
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

fn compileEmbeddedCObject(b: *std.Build, c_source: std.Build.LazyPath, obj_name: []const u8) std.Build.LazyPath {
    const cc = b.addSystemCommand(&.{ b.graph.zig_exe, "cc", "-c", "-O2", "-x", "c" });
    cc.addFileArg(c_source);
    cc.addArg("-o");
    return cc.addOutputFileArg(obj_name);
}

const AssetBlob = struct {
    rel_file: []const u8,
    bytes: []const u8,
    content_type: []const u8,
    etag: []const u8,
    index: usize,
};

const RouteMapping = struct {
    url_path: []const u8,
    blob_index: usize,
    immutable: bool,
};

const ManifestLookup = struct {
    key: []const u8,
    url_path: []const u8,
};

pub fn addEmbeddedViteAssets(b: *std.Build, options: Options) EmbeddedViteAssets {
    const alloc = b.allocator;
    const files = b.addWriteFiles();

    const obj_name = b.fmt("{s}.o", .{options.symbol_name});
    const manifest_rel = b.pathJoin(&.{ options.public_static_dir, options.manifest_filename });
    const static_dir = b.root.openDir(b.graph.io, options.public_static_dir, .{}) catch |err| {
        const fail = b.addFail(b.fmt(
            "Missing Vite output directory '{s}' ({s}). Run Vite first (e.g. `pixi run cafe-assets` or `pixi run cafe-build`).",
            .{ options.public_static_dir, @errorName(err) },
        ));
        const stub_c = files.add("embedded_vite_assets.c", stubCSource(b, options.symbol_name));
        const stub_mojo = files.add(options.manifest_module_name, stubMojoManifest());
        return .{
            .c_source = stub_c,
            .object_file = compileEmbeddedCObject(b, stub_c, obj_name),
            .mojo_include_dir = files.getDirectory(),
            .manifest_mojo = stub_mojo,
            .fail_step = &fail.step,
        };
    };
    defer static_dir.close(b.graph.io);

    const manifest_bytes = static_dir.readFileAlloc(b.graph.io, options.manifest_filename, alloc, .unlimited) catch |err| {
        const fail = b.addFail(b.fmt(
            "Missing Vite manifest '{s}' ({s}). Run Vite first (e.g. `pixi run cafe-assets` or `pixi run cafe-build`).",
            .{ manifest_rel, @errorName(err) },
        ));
        const stub_c = files.add("embedded_vite_assets.c", stubCSource(b, options.symbol_name));
        const stub_mojo = files.add(options.manifest_module_name, stubMojoManifest());
        return .{
            .c_source = stub_c,
            .object_file = compileEmbeddedCObject(b, stub_c, obj_name),
            .mojo_include_dir = files.getDirectory(),
            .manifest_mojo = stub_mojo,
            .fail_step = &fail.step,
        };
    };
    b.dependOnFileContents(b.path(manifest_rel));

    const parsed = std.json.parseFromSlice(std.json.Value, alloc, manifest_bytes, .{}) catch |err| {
        const fail = b.addFail(b.fmt(
            "Invalid Vite manifest JSON '{s}': {s}",
            .{ manifest_rel, @errorName(err) },
        ));
        const stub_c = files.add("embedded_vite_assets.c", stubCSource(b, options.symbol_name));
        const stub_mojo = files.add(options.manifest_module_name, stubMojoManifest());
        return .{
            .c_source = stub_c,
            .object_file = compileEmbeddedCObject(b, stub_c, obj_name),
            .mojo_include_dir = files.getDirectory(),
            .manifest_mojo = stub_mojo,
            .fail_step = &fail.step,
        };
    };

    if (parsed.value != .object) {
        const fail = b.addFail(b.fmt("Vite manifest '{s}' root must be a JSON object", .{manifest_rel}));
        const stub_c = files.add("embedded_vite_assets.c", stubCSource(b, options.symbol_name));
        const stub_mojo = files.add(options.manifest_module_name, stubMojoManifest());
        return .{
            .c_source = stub_c,
            .object_file = compileEmbeddedCObject(b, stub_c, obj_name),
            .mojo_include_dir = files.getDirectory(),
            .manifest_mojo = stub_mojo,
            .fail_step = &fail.step,
        };
    }

    // Collect deterministic sorted manifest keys.
    var src_keys: std.ArrayList([]const u8) = .empty;
    var key_it = parsed.value.object.iterator();
    while (key_it.next()) |kv| {
        src_keys.append(alloc, kv.key_ptr.*) catch @panic("OOM");
    }
    std.mem.sort([]const u8, src_keys.items, {}, struct {
        fn lessThan(_: void, lhs: []const u8, rhs: []const u8) bool {
            return std.mem.lessThan(u8, lhs, rhs);
        }
    }.lessThan);

    var blobs: std.ArrayList(AssetBlob) = .empty;
    var routes: std.ArrayList(RouteMapping) = .empty;
    var lookups: std.ArrayList(ManifestLookup) = .empty;

    for (src_keys.items) |src_key| {
        const entry_val = parsed.value.object.get(src_key) orelse continue;
        if (entry_val != .object) continue;
        const file_val = entry_val.object.get("file") orelse continue;
        if (file_val != .string or file_val.string.len == 0) continue;
        const rel_file = file_val.string;

        const blob_idx = ensureBlob(b, static_dir, options.public_static_dir, rel_file, &blobs) catch |err| {
            const fail = b.addFail(b.fmt(
                "Vite manifest entry '{s}' references missing file '{s}/{s}' ({s})",
                .{ src_key, options.public_static_dir, rel_file, @errorName(err) },
            ));
            const stub_c = files.add("embedded_vite_assets.c", stubCSource(b, options.symbol_name));
            const stub_mojo = files.add(options.manifest_module_name, stubMojoManifest());
            return .{
                .c_source = stub_c,
                .object_file = compileEmbeddedCObject(b, stub_c, obj_name),
                .mojo_include_dir = files.getDirectory(),
                .manifest_mojo = stub_mojo,
                .fail_step = &fail.step,
            };
        };

        const hashed_url = b.fmt("{s}{s}", .{ options.url_prefix, rel_file });
        appendUniqueRoute(alloc, &routes, hashed_url, blob_idx, true);

        const logical_url = b.fmt("{s}{s}", .{ options.url_prefix, src_key });
        appendUniqueRoute(alloc, &routes, logical_url, blob_idx, false);
        appendUniqueLookup(alloc, &lookups, src_key, hashed_url);

        if (entry_val.object.get("name")) |name_val| {
            if (name_val == .string and name_val.string.len > 0) {
                appendUniqueLookup(alloc, &lookups, name_val.string, hashed_url);
            }
        }

        // Also embed any CSS files extracted by Vite for JS entry points (`entry.css`).
        if (entry_val.object.get("css")) |css_val| {
            if (css_val == .array) {
                for (css_val.array.items) |css_item| {
                    if (css_item != .string or css_item.string.len == 0) continue;
                    const css_idx = ensureBlob(b, static_dir, options.public_static_dir, css_item.string, &blobs) catch continue;
                    const css_url = b.fmt("{s}{s}", .{ options.url_prefix, css_item.string });
                    appendUniqueRoute(alloc, &routes, css_url, css_idx, true);
                }
            }
        }
    }

    const c_text = generateCSource(b, options.symbol_name, blobs.items, routes.items);
    const mojo_text = generateMojoManifest(b, lookups.items);

    const c_source = files.add("embedded_vite_assets.c", c_text);
    const manifest_mojo = files.add(options.manifest_module_name, mojo_text);
    return .{
        .c_source = c_source,
        .object_file = compileEmbeddedCObject(b, c_source, obj_name),
        .mojo_include_dir = files.getDirectory(),
        .manifest_mojo = manifest_mojo,
        .fail_step = null,
    };
}

fn ensureBlob(
    b: *std.Build,
    static_dir: std.Io.Dir,
    public_static_dir: []const u8,
    rel_file: []const u8,
    blobs: *std.ArrayList(AssetBlob),
) !usize {
    for (blobs.items) |blob| {
        if (std.mem.eql(u8, blob.rel_file, rel_file)) return blob.index;
    }
    const disk_rel = b.pathJoin(&.{ public_static_dir, rel_file });
    const bytes = try static_dir.readFileAlloc(b.graph.io, rel_file, b.allocator, .unlimited);
    b.dependOnFileContents(b.path(disk_rel));
    const idx = blobs.items.len;
    const etag = b.fmt("\"vite-{s}-{d}\"", .{ sanitizeEtagToken(b.allocator, rel_file), bytes.len });
    blobs.append(b.allocator, .{
        .rel_file = rel_file,
        .bytes = bytes,
        .content_type = mimeForPath(rel_file),
        .etag = etag,
        .index = idx,
    }) catch @panic("OOM");
    return idx;
}

fn appendUniqueRoute(
    alloc: std.mem.Allocator,
    routes: *std.ArrayList(RouteMapping),
    url_path: []const u8,
    blob_index: usize,
    immutable: bool,
) void {
    for (routes.items) |existing| {
        if (std.mem.eql(u8, existing.url_path, url_path)) return;
    }
    routes.append(alloc, .{
        .url_path = url_path,
        .blob_index = blob_index,
        .immutable = immutable,
    }) catch @panic("OOM");
}

fn appendUniqueLookup(
    alloc: std.mem.Allocator,
    lookups: *std.ArrayList(ManifestLookup),
    key: []const u8,
    url_path: []const u8,
) void {
    for (lookups.items) |existing| {
        if (std.mem.eql(u8, existing.key, key)) return;
    }
    lookups.append(alloc, .{ .key = key, .url_path = url_path }) catch @panic("OOM");
}

fn sanitizeEtagToken(alloc: std.mem.Allocator, path: []const u8) []const u8 {
    var out = alloc.alloc(u8, path.len) catch @panic("OOM");
    for (path, 0..) |c, i| {
        const ok = (c >= 'a' and c <= 'z') or
            (c >= 'A' and c <= 'Z') or
            (c >= '0' and c <= '9') or
            c == '-' or c == '_' or c == '.';
        out[i] = if (ok) c else '_';
    }
    return out;
}

fn mimeForPath(path: []const u8) []const u8 {
    if (std.mem.endsWith(u8, path, ".css")) return "text/css; charset=utf-8";
    if (std.mem.endsWith(u8, path, ".js") or std.mem.endsWith(u8, path, ".mjs")) {
        return "application/javascript; charset=utf-8";
    }
    if (std.mem.endsWith(u8, path, ".json")) return "application/json; charset=utf-8";
    if (std.mem.endsWith(u8, path, ".svg")) return "image/svg+xml";
    if (std.mem.endsWith(u8, path, ".png")) return "image/png";
    if (std.mem.endsWith(u8, path, ".jpg") or std.mem.endsWith(u8, path, ".jpeg")) return "image/jpeg";
    if (std.mem.endsWith(u8, path, ".webp")) return "image/webp";
    if (std.mem.endsWith(u8, path, ".ico")) return "image/x-icon";
    if (std.mem.endsWith(u8, path, ".woff2")) return "font/woff2";
    if (std.mem.endsWith(u8, path, ".woff")) return "font/woff";
    if (std.mem.endsWith(u8, path, ".wasm")) return "application/wasm";
    if (std.mem.endsWith(u8, path, ".html")) return "text/html; charset=utf-8";
    if (std.mem.endsWith(u8, path, ".txt")) return "text/plain; charset=utf-8";
    return "application/octet-stream";
}

fn appendEscapedCString(buf: *std.ArrayList(u8), alloc: std.mem.Allocator, text: []const u8) void {
    buf.append(alloc, '"') catch @panic("OOM");
    for (text) |c| {
        switch (c) {
            '\\' => buf.appendSlice(alloc, "\\\\") catch @panic("OOM"),
            '"' => buf.appendSlice(alloc, "\\\"") catch @panic("OOM"),
            '\n' => buf.appendSlice(alloc, "\\n") catch @panic("OOM"),
            '\r' => buf.appendSlice(alloc, "\\r") catch @panic("OOM"),
            else => buf.append(alloc, c) catch @panic("OOM"),
        }
    }
    buf.append(alloc, '"') catch @panic("OOM");
}

fn generateCSource(
    b: *std.Build,
    symbol_name: []const u8,
    blobs: []const AssetBlob,
    routes: []const RouteMapping,
) []const u8 {
    const alloc = b.allocator;
    var out: std.ArrayList(u8) = .empty;
    out.appendSlice(alloc,
        \\/* Auto-generated from Vite public/static/ + manifest.json by native_build/vite_assets.zig */
        \\#include <stddef.h>
        \\#include <stdint.h>
        \\#include <string.h>
        \\
    ) catch @panic("OOM");

    for (blobs) |blob| {
        out.appendSlice(alloc, b.fmt("static const uint8_t kViteBlob_{d}[] = {{\n", .{blob.index})) catch @panic("OOM");
        if (blob.bytes.len == 0) {
            out.appendSlice(alloc, "  0\n") catch @panic("OOM");
        } else {
            var i: usize = 0;
            while (i < blob.bytes.len) : (i += 1) {
                if (i % 16 == 0) out.appendSlice(alloc, "  ") catch @panic("OOM");
                out.appendSlice(alloc, b.fmt("0x{x:0>2}", .{blob.bytes[i]})) catch @panic("OOM");
                if (i + 1 < blob.bytes.len) out.append(alloc, ',') catch @panic("OOM");
                if ((i + 1) % 16 == 0 or i + 1 == blob.bytes.len) {
                    out.append(alloc, '\n') catch @panic("OOM");
                }
            }
        }
        out.appendSlice(alloc, "};\n\n") catch @panic("OOM");
    }

    out.appendSlice(alloc,
        \\typedef struct ViteEmbeddedEntry {
        \\  const char *url_path;
        \\  size_t url_len;
        \\  const uint8_t *data;
        \\  size_t data_len;
        \\  const char *content_type;
        \\  size_t content_type_len;
        \\  const char *etag;
        \\  size_t etag_len;
        \\  int32_t immutable;
        \\} ViteEmbeddedEntry;
        \\
        \\static const ViteEmbeddedEntry kViteEntries[] = {
        \\
    ) catch @panic("OOM");

    for (routes) |route| {
        const blob = blobs[route.blob_index];
        out.appendSlice(alloc, "  { ") catch @panic("OOM");
        appendEscapedCString(&out, alloc, route.url_path);
        out.appendSlice(alloc, b.fmt(", {d}, kViteBlob_{d}, {d}, ", .{
            route.url_path.len,
            blob.index,
            blob.bytes.len,
        })) catch @panic("OOM");
        appendEscapedCString(&out, alloc, blob.content_type);
        out.appendSlice(alloc, b.fmt(", {d}, ", .{blob.content_type.len})) catch @panic("OOM");
        appendEscapedCString(&out, alloc, blob.etag);
        out.appendSlice(alloc, b.fmt(", {d}, {d} }},\n", .{
            blob.etag.len,
            @as(i32, if (route.immutable) 1 else 0),
        })) catch @panic("OOM");
    }

    out.appendSlice(alloc, b.fmt(
        \\}};
        \\
        \\static const size_t kViteEntryCount = {d};
        \\
        \\int32_t {s}(
        \\    const char *path,
        \\    size_t path_len,
        \\    size_t *out_data,
        \\    size_t *out_len,
        \\    size_t *out_ct,
        \\    size_t *out_ct_len,
        \\    size_t *out_etag,
        \\    size_t *out_etag_len,
        \\    int32_t *out_immutable) {{
        \\  if (!path || path_len == 0 || path[path_len - 1] == '/') {{
        \\    return 0;
        \\  }}
        \\  for (size_t i = 0; i < path_len; ++i) {{
        \\    if (path[i] == '\0' || path[i] == '\\') return 0;
        \\    if (i + 1 < path_len && path[i] == '.' && path[i + 1] == '.') return 0;
        \\  }}
        \\  for (size_t i = 0; i < kViteEntryCount; ++i) {{
        \\    const ViteEmbeddedEntry *e = &kViteEntries[i];
        \\    if (e->url_len == path_len && memcmp(e->url_path, path, path_len) == 0) {{
        \\      if (out_data) *out_data = (size_t)(uintptr_t)e->data;
        \\      if (out_len) *out_len = e->data_len;
        \\      if (out_ct) *out_ct = (size_t)(uintptr_t)e->content_type;
        \\      if (out_ct_len) *out_ct_len = e->content_type_len;
        \\      if (out_etag) *out_etag = (size_t)(uintptr_t)e->etag;
        \\      if (out_etag_len) *out_etag_len = e->etag_len;
        \\      if (out_immutable) *out_immutable = e->immutable;
        \\      return 1;
        \\    }}
        \\  }}
        \\  return 0;
        \\}}
        \\
    , .{ routes.len, symbol_name })) catch @panic("OOM");

    return out.items;
}

fn generateMojoManifest(b: *std.Build, lookups: []const ManifestLookup) []const u8 {
    const alloc = b.allocator;
    var out: std.ArrayList(u8) = .empty;
    out.appendSlice(alloc,
        \\"""Auto-generated compile-time Vite asset URL manifest (from Vite `manifest.json`)."""
        \\
        \\
        \\def asset_url[src: StaticString]() -> StaticString:
        \\    """Resolve a Vite source path or entry name to its content-hashed `/static/...` URL."""
        \\
    ) catch @panic("OOM");

    if (lookups.len == 0) {
        out.appendSlice(alloc,
            \\    comptime assert False, "Vite manifest.json contains no asset entries"
            \\    return ""
            \\
        ) catch @panic("OOM");
        return out.items;
    }

    for (lookups, 0..) |entry, i| {
        const kw = if (i == 0) "comptime if" else "elif";
        out.appendSlice(alloc, b.fmt("    {s} src == \"{s}\":\n        return \"{s}\"\n", .{
            kw,
            entry.key,
            entry.url_path,
        })) catch @panic("OOM");
    }
    out.appendSlice(alloc,
        \\    else:
        \\        comptime assert False, "Asset path not found in Vite manifest.json"
        \\
    ) catch @panic("OOM");
    return out.items;
}

fn stubCSource(b: *std.Build, symbol_name: []const u8) []const u8 {
    return b.fmt(
        \\#include <stddef.h>
        \\#include <stdint.h>
        \\int32_t {s}(const char *p, size_t pl, size_t *d, size_t *dl, size_t *c, size_t *cl, size_t *e, size_t *el, int32_t *im) {{
        \\  (void)p; (void)pl; (void)d; (void)dl; (void)c; (void)cl; (void)e; (void)el; (void)im;
        \\  return 0;
        \\}}
        \\
    , .{symbol_name});
}

fn stubMojoManifest() []const u8 {
    return
    \\"""Placeholder manifest generated when Vite `manifest.json` is missing."""
    \\
    \\
    \\def asset_url[src: StaticString]() -> StaticString:
    \\    comptime assert False, "Run Vite first (`pixi run cafe-assets`) to generate manifest.json"
    \\    return ""
    \\
    ;
}
