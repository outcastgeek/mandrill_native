//! Reusable Zig compile-time embedder for flat-key JSON i18n translation files (`locales/*.json`).
//!
//! Inspired by Go's `//go:embed *.json` + `i18n.Bundle.LoadJSON`:
//!   1. Walks `locales_dir` (`*.json`, where `<lang>.json` names the BCP-47 locale tag, e.g.
//!      `en-US.json`, `fr.json`, `fr-CA.json`), registering file dependencies for incremental rebuilds.
//!   2. Validates every JSON file at compile time as a flat `{ "key": "template" }` string map.
//!   3. Embeds both the parsed `(lang, key, template)` catalog table AND the raw `.json` files
//!      verbatim in `.rodata` C storage (`embedded_i18n_locales.c`, zero runtime JSON parsing,
//!      zero heap allocations, zero disk I/O).
//!   4. Parses `{arg}` placeholders (matching `effect_server_web.Template.parse`), rejecting
//!      malformed braces and cross-locale placeholder mismatches at Zig build time.
//!
//! Pure data embedder only: NEVER generates `.mojo` source files. Compile-time i18n schemas,
//! BCP-47 culture graphs, and `MessageContract` lists are declared directly in pure Mojo via
//! `effect_server_web.I18nCatalog` (`I18nSchema`).
const std = @import("std");

pub const Options = struct {
    /// Directory containing `<lang>.json` translation files (relative to consumer build root).
    locales_dir: []const u8 = "locales",
    /// Exported C symbol prefix consumed by `effect_server_web.EmbeddedLocaleBundle[Prefix]`.
    symbol_prefix: []const u8 = "effect_web_i18n",
};

pub const EmbeddedI18nLocales = struct {
    /// Generated C source embedding parsed catalog rows and raw `<lang>.json` bytes in `.rodata`.
    c_source: std.Build.LazyPath,
    /// Pre-compiled cached `.o` object file of `c_source` (link directly to skip re-parsing C byte arrays).
    object_file: std.Build.LazyPath,
    /// Optional failure step when `locales/` is missing or contains invalid translation JSON.
    fail_step: ?*std.Build.Step = null,
};

fn compileEmbeddedCObject(b: *std.Build, c_source: std.Build.LazyPath, obj_name: []const u8) std.Build.LazyPath {
    const cc = b.addSystemCommand(&.{ b.graph.zig_exe, "cc", "-c", "-O2", "-x", "c" });
    cc.addFileArg(c_source);
    cc.addArg("-o");
    return cc.addOutputFileArg(obj_name);
}

const LocaleFile = struct {
    lang: []const u8,
    lang_lower: []const u8,
    filename: []const u8,
    raw_bytes: []const u8,
    etag: []const u8,
    index: usize,
};

const CatalogRow = struct {
    lang: []const u8,
    key: []const u8,
    template: []const u8,
};

const KeySchema = struct {
    key: []const u8,
    first_file: []const u8,
    args: []const []const u8,
};

const PlaceholderError = error{
    NestedOpenBrace,
    UnclosedOrEmptyPlaceholder,
    UnmatchedCloseBrace,
    InvalidPlaceholderName,
};

fn isValidPlaceholderName(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |c| {
        if (c <= 0x20 or c >= 0x7f or c == '"' or c == '\'' or c == '\\' or c == '{' or c == '}') {
            return false;
        }
    }
    return true;
}

/// Extract sorted unique `{arg}` placeholders using exact `effect_server_web.Template.parse` rules.
fn extractTemplatePlaceholders(alloc: std.mem.Allocator, text: []const u8) PlaceholderError![]const []const u8 {
    var args: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        const c = text[i];
        if (c == '{') {
            if (i + 1 < text.len and text[i + 1] == '{') {
                i += 2;
                continue;
            }
            const start = i + 1;
            var end = start;
            while (end < text.len and text[end] != '}') : (end += 1) {
                if (text[end] == '{') {
                    return error.NestedOpenBrace;
                }
            }
            if (end >= text.len or end == start) {
                return error.UnclosedOrEmptyPlaceholder;
            }
            const name = text[start..end];
            if (!isValidPlaceholderName(name)) {
                return error.InvalidPlaceholderName;
            }
            appendUniqueString(alloc, &args, name);
            i = end + 1;
        } else if (c == '}') {
            if (i + 1 < text.len and text[i + 1] == '}') {
                i += 2;
                continue;
            }
            return error.UnmatchedCloseBrace;
        } else {
            i += 1;
        }
    }
    std.mem.sort([]const u8, args.items, {}, struct {
        fn lessThan(_: void, lhs: []const u8, rhs: []const u8) bool {
            return std.mem.lessThan(u8, lhs, rhs);
        }
    }.lessThan);
    return args.items;
}

fn placeholdersEqual(a: []const []const u8, b: []const []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (!std.mem.eql(u8, x, y)) return false;
    }
    return true;
}

fn formatPlaceholderList(alloc: std.mem.Allocator, args: []const []const u8) []const u8 {
    if (args.len == 0) return "[]";
    var buf: std.ArrayList(u8) = .empty;
    buf.append(alloc, '[') catch @panic("OOM");
    for (args, 0..) |arg, idx| {
        if (idx > 0) buf.appendSlice(alloc, ", ") catch @panic("OOM");
        buf.append(alloc, '{') catch @panic("OOM");
        buf.appendSlice(alloc, arg) catch @panic("OOM");
        buf.append(alloc, '}') catch @panic("OOM");
    }
    buf.append(alloc, ']') catch @panic("OOM");
    return buf.items;
}

fn findKeySchema(schemas: []const KeySchema, key: []const u8) ?*const KeySchema {
    for (schemas) |*s| {
        if (std.mem.eql(u8, s.key, key)) return s;
    }
    return null;
}

pub fn addEmbeddedI18nLocales(b: *std.Build, options: Options) EmbeddedI18nLocales {
    const alloc = b.allocator;
    const files = b.addWriteFiles();

    const dir = b.root.openDir(b.graph.io, options.locales_dir, .{ .iterate = true }) catch |err| {
        return makeFailure(
            b,
            files,
            options,
            b.fmt("Missing locales directory '{s}' ({s})", .{ options.locales_dir, @errorName(err) }),
        );
    };
    defer dir.close(b.graph.io);
    b.dependOnDirectoryContents(b.path(options.locales_dir));

    var filenames: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (it.next(b.graph.io) catch null) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.name, ".json")) continue;
        filenames.append(alloc, alloc.dupe(u8, entry.name) catch @panic("OOM")) catch @panic("OOM");
    }
    std.mem.sort([]const u8, filenames.items, {}, struct {
        fn lessThan(_: void, lhs: []const u8, rhs: []const u8) bool {
            return std.mem.lessThan(u8, lhs, rhs);
        }
    }.lessThan);

    if (filenames.items.len == 0) {
        return makeFailure(
            b,
            files,
            options,
            b.fmt("No *.json locale files found in '{s}'", .{options.locales_dir}),
        );
    }

    var locale_files: std.ArrayList(LocaleFile) = .empty;
    var rows: std.ArrayList(CatalogRow) = .empty;
    var key_schemas: std.ArrayList(KeySchema) = .empty;

    for (filenames.items, 0..) |fname, idx| {
        const lang = fname[0 .. fname.len - ".json".len];
        if (lang.len == 0) continue;
        const disk_rel = b.pathJoin(&.{ options.locales_dir, fname });
        b.dependOnFileContents(b.path(disk_rel));

        const raw_bytes = dir.readFileAlloc(b.graph.io, fname, alloc, .unlimited) catch |err| {
            return makeFailure(
                b,
                files,
                options,
                b.fmt("Failed to read locale file '{s}': {s}", .{ disk_rel, @errorName(err) }),
            );
        };

        const parsed = std.json.parseFromSlice(std.json.Value, alloc, raw_bytes, .{}) catch |err| {
            return makeFailure(
                b,
                files,
                options,
                b.fmt("Invalid JSON in locale file '{s}': {s}", .{ disk_rel, @errorName(err) }),
            );
        };
        if (parsed.value != .object) {
            return makeFailure(
                b,
                files,
                options,
                b.fmt("Locale file '{s}' root must be a flat JSON string map object", .{disk_rel}),
            );
        }

        const lang_lower = toLowerAscii(alloc, lang);
        var hash_out: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(raw_bytes, &hash_out, .{});
        const etag = b.fmt("\"i18n-{s}-{x:0>2}{x:0>2}{x:0>2}{x:0>2}{x:0>2}{x:0>2}\"", .{
            lang_lower,
            hash_out[0],
            hash_out[1],
            hash_out[2],
            hash_out[3],
            hash_out[4],
            hash_out[5],
        });
        locale_files.append(alloc, .{
            .lang = lang,
            .lang_lower = lang_lower,
            .filename = fname,
            .raw_bytes = raw_bytes,
            .etag = etag,
            .index = idx,
        }) catch @panic("OOM");

        var msg_keys: std.ArrayList([]const u8) = .empty;
        var kit = parsed.value.object.iterator();
        while (kit.next()) |kv| {
            msg_keys.append(alloc, kv.key_ptr.*) catch @panic("OOM");
        }
        std.mem.sort([]const u8, msg_keys.items, {}, struct {
            fn lessThan(_: void, lhs: []const u8, rhs: []const u8) bool {
                return std.mem.lessThan(u8, lhs, rhs);
            }
        }.lessThan);

        for (msg_keys.items) |k| {
            const val = parsed.value.object.get(k) orelse continue;
            if (val != .string) {
                return makeFailure(
                    b,
                    files,
                    options,
                    b.fmt("Locale file '{s}' key '{s}' must map to a JSON string value", .{ disk_rel, k }),
                );
            }
            const parsed_args = extractTemplatePlaceholders(alloc, val.string) catch |err| {
                const detail = switch (err) {
                    error.NestedOpenBrace => "nested '{' inside template placeholder",
                    error.UnclosedOrEmptyPlaceholder => "unclosed or empty '{}' template placeholder",
                    error.UnmatchedCloseBrace => "unmatched '}' in message template",
                    error.InvalidPlaceholderName => "invalid placeholder identifier characters",
                };
                return makeFailure(
                    b,
                    files,
                    options,
                    b.fmt("Locale file '{s}' key '{s}' has invalid template: {s}", .{ disk_rel, k, detail }),
                );
            };

            if (findKeySchema(key_schemas.items, k)) |existing| {
                if (!placeholdersEqual(existing.args, parsed_args)) {
                    return makeFailure(
                        b,
                        files,
                        options,
                        b.fmt(
                            "Locale placeholder mismatch for key '{s}': '{s}' defines {s} but '{s}' defines {s}",
                            .{
                                k,
                                existing.first_file,
                                formatPlaceholderList(alloc, existing.args),
                                disk_rel,
                                formatPlaceholderList(alloc, parsed_args),
                            },
                        ),
                    );
                }
            } else {
                key_schemas.append(alloc, .{
                    .key = k,
                    .first_file = disk_rel,
                    .args = parsed_args,
                }) catch @panic("OOM");
            }

            rows.append(alloc, .{
                .lang = lang,
                .key = k,
                .template = val.string,
            }) catch @panic("OOM");
        }
    }

    const c_text = generateCSource(b, options.symbol_prefix, locale_files.items, rows.items);
    const c_source = files.add("embedded_i18n_locales.c", c_text);
    return .{
        .c_source = c_source,
        .object_file = compileEmbeddedCObject(b, c_source, "embedded_i18n_locales.o"),
        .fail_step = null,
    };
}

fn makeFailure(
    b: *std.Build,
    files: *std.Build.Step.WriteFile,
    options: Options,
    msg: []const u8,
) EmbeddedI18nLocales {
    const fail = b.addFail(msg);
    const stub_c = files.add("embedded_i18n_locales.c", stubCSource(b, options.symbol_prefix));
    return .{
        .c_source = stub_c,
        .object_file = compileEmbeddedCObject(b, stub_c, "embedded_i18n_locales.o"),
        .fail_step = &fail.step,
    };
}

fn toLowerAscii(alloc: std.mem.Allocator, text: []const u8) []const u8 {
    var out = alloc.alloc(u8, text.len) catch @panic("OOM");
    for (text, 0..) |c, i| {
        out[i] = if (c >= 'A' and c <= 'Z') c + 32 else c;
    }
    return out;
}

fn appendUniqueString(alloc: std.mem.Allocator, list: *std.ArrayList([]const u8), item: []const u8) void {
    for (list.items) |existing| {
        if (std.mem.eql(u8, existing, item)) return;
    }
    list.append(alloc, item) catch @panic("OOM");
}

fn appendEscapedCString(buf: *std.ArrayList(u8), alloc: std.mem.Allocator, text: []const u8) void {
    buf.append(alloc, '"') catch @panic("OOM");
    for (text) |c| {
        switch (c) {
            '\\' => buf.appendSlice(alloc, "\\\\") catch @panic("OOM"),
            '"' => buf.appendSlice(alloc, "\\\"") catch @panic("OOM"),
            '\n' => buf.appendSlice(alloc, "\\n") catch @panic("OOM"),
            '\r' => buf.appendSlice(alloc, "\\r") catch @panic("OOM"),
            '\t' => buf.appendSlice(alloc, "\\t") catch @panic("OOM"),
            else => {
                if (c < 0x20 or c >= 0x7f) {
                    const hex = std.fmt.allocPrint(alloc, "\\x{x:0>2}", .{c}) catch @panic("OOM");
                    buf.appendSlice(alloc, hex) catch @panic("OOM");
                    // Prevent C hex escape greediness if followed by a hex digit.
                    buf.appendSlice(alloc, "\"\"") catch @panic("OOM");
                } else {
                    buf.append(alloc, c) catch @panic("OOM");
                }
            },
        }
    }
    buf.append(alloc, '"') catch @panic("OOM");
}

fn generateCSource(
    b: *std.Build,
    prefix: []const u8,
    locale_files: []const LocaleFile,
    rows: []const CatalogRow,
) []const u8 {
    const alloc = b.allocator;
    var out: std.ArrayList(u8) = .empty;
    out.appendSlice(alloc,
        \\// Auto-generated from locales/*.json by native_build/i18n_locales.zig
        \\#include <stddef.h>
        \\#include <stdint.h>
        \\#include <string.h>
        \\
    ) catch @panic("OOM");

    for (locale_files) |lf| {
        out.appendSlice(alloc, b.fmt("static const uint8_t kLocaleJson_{d}[] = {{\n", .{lf.index})) catch @panic("OOM");
        if (lf.raw_bytes.len == 0) {
            out.appendSlice(alloc, "  0\n") catch @panic("OOM");
        } else {
            var i: usize = 0;
            while (i < lf.raw_bytes.len) : (i += 1) {
                if (i % 16 == 0) out.appendSlice(alloc, "  ") catch @panic("OOM");
                out.appendSlice(alloc, b.fmt("0x{x:0>2}", .{lf.raw_bytes[i]})) catch @panic("OOM");
                if (i + 1 < lf.raw_bytes.len) out.append(alloc, ',') catch @panic("OOM");
                if ((i + 1) % 16 == 0 or i + 1 == lf.raw_bytes.len) {
                    out.append(alloc, '\n') catch @panic("OOM");
                }
            }
        }
        out.appendSlice(alloc, "};\n\n") catch @panic("OOM");
    }

    out.appendSlice(alloc,
        \\typedef struct EmbeddedLocaleJsonEntry {
        \\  const char *lang_lower;
        \\  size_t lang_len;
        \\  const uint8_t *data;
        \\  size_t data_len;
        \\  const char *etag;
        \\  size_t etag_len;
        \\} EmbeddedLocaleJsonEntry;
        \\
        \\static const EmbeddedLocaleJsonEntry kLocaleJsonEntries[] = {
        \\
    ) catch @panic("OOM");

    for (locale_files) |lf| {
        out.appendSlice(alloc, "  { ") catch @panic("OOM");
        appendEscapedCString(&out, alloc, lf.lang_lower);
        out.appendSlice(alloc, b.fmt(", {d}, kLocaleJson_{d}, {d}, ", .{
            lf.lang_lower.len,
            lf.index,
            lf.raw_bytes.len,
        })) catch @panic("OOM");
        appendEscapedCString(&out, alloc, lf.etag);
        out.appendSlice(alloc, b.fmt(", {d} }},\n", .{lf.etag.len})) catch @panic("OOM");
    }

    out.appendSlice(alloc, b.fmt(
        \\}};
        \\static const size_t kLocaleJsonCount = {d};
        \\
        \\typedef struct EmbeddedI18nRow {{
        \\  const char *lang;
        \\  size_t lang_len;
        \\  const char *key;
        \\  size_t key_len;
        \\  const char *tpl;
        \\  size_t tpl_len;
        \\}} EmbeddedI18nRow;
        \\
        \\static const EmbeddedI18nRow kI18nRows[] = {{
        \\
    , .{locale_files.len})) catch @panic("OOM");

    for (rows) |row| {
        out.appendSlice(alloc, "  { ") catch @panic("OOM");
        appendEscapedCString(&out, alloc, row.lang);
        out.appendSlice(alloc, b.fmt(", {d}, ", .{row.lang.len})) catch @panic("OOM");
        appendEscapedCString(&out, alloc, row.key);
        out.appendSlice(alloc, b.fmt(", {d}, ", .{row.key.len})) catch @panic("OOM");
        appendEscapedCString(&out, alloc, row.template);
        out.appendSlice(alloc, b.fmt(", {d} }},\n", .{row.template.len})) catch @panic("OOM");
    }

    out.appendSlice(alloc, b.fmt(
        \\}};
        \\static const size_t kI18nRowCount = {d};
        \\
        \\size_t {s}_count(void) {{
        \\  return kI18nRowCount;
        \\}}
        \\
        \\int32_t {s}_entry_at(
        \\    size_t index,
        \\    size_t *out_lang,
        \\    size_t *out_lang_len,
        \\    size_t *out_key,
        \\    size_t *out_key_len,
        \\    size_t *out_tpl,
        \\    size_t *out_tpl_len) {{
        \\  if (index >= kI18nRowCount) return 0;
        \\  const EmbeddedI18nRow *r = &kI18nRows[index];
        \\  if (out_lang) *out_lang = (size_t)(uintptr_t)r->lang;
        \\  if (out_lang_len) *out_lang_len = r->lang_len;
        \\  if (out_key) *out_key = (size_t)(uintptr_t)r->key;
        \\  if (out_key_len) *out_key_len = r->key_len;
        \\  if (out_tpl) *out_tpl = (size_t)(uintptr_t)r->tpl;
        \\  if (out_tpl_len) *out_tpl_len = r->tpl_len;
        \\  return 1;
        \\}}
        \\
        \\static int ascii_eq_ci(const char *a, const char *b_lower, size_t n) {{
        \\  for (size_t i = 0; i < n; ++i) {{
        \\    unsigned char c = (unsigned char)a[i];
        \\    if (c >= 'A' && c <= 'Z') c = (unsigned char)(c + 32);
        \\    if (c != (unsigned char)b_lower[i]) return 0;
        \\  }}
        \\  return 1;
        \\}}
        \\
        \\int32_t {s}_json_lookup(
        \\    const char *lang,
        \\    size_t lang_len,
        \\    size_t *out_data,
        \\    size_t *out_len,
        \\    size_t *out_etag,
        \\    size_t *out_etag_len) {{
        \\  if (!lang || lang_len == 0) return 0;
        \\  for (size_t i = 0; i < lang_len; ++i) {{
        \\    char c = lang[i];
        \\    if (c == '\0' || c == '/' || c == '\\' || c == '.') return 0;
        \\  }}
        \\  for (size_t i = 0; i < kLocaleJsonCount; ++i) {{
        \\    const EmbeddedLocaleJsonEntry *e = &kLocaleJsonEntries[i];
        \\    if (e->lang_len == lang_len && ascii_eq_ci(lang, e->lang_lower, lang_len)) {{
        \\      if (out_data) *out_data = (size_t)(uintptr_t)e->data;
        \\      if (out_len) *out_len = e->data_len;
        \\      if (out_etag) *out_etag = (size_t)(uintptr_t)e->etag;
        \\      if (out_etag_len) *out_etag_len = e->etag_len;
        \\      return 1;
        \\    }}
        \\  }}
        \\  return 0;
        \\}}
        \\
    , .{ rows.len, prefix, prefix, prefix })) catch @panic("OOM");

    return out.items;
}

fn stubCSource(b: *std.Build, prefix: []const u8) []const u8 {
    return b.fmt(
        \\#include <stddef.h>
        \\#include <stdint.h>
        \\size_t {s}_count(void) {{ return 0; }}
        \\int32_t {s}_entry_at(size_t i, size_t *a, size_t *b, size_t *c, size_t *d, size_t *e, size_t *f) {{
        \\  (void)i; (void)a; (void)b; (void)c; (void)d; (void)e; (void)f; return 0;
        \\}}
        \\int32_t {s}_json_lookup(const char *l, size_t ll, size_t *a, size_t *b, size_t *c, size_t *d) {{
        \\  (void)l; (void)ll; (void)a; (void)b; (void)c; (void)d; return 0;
        \\}}
        \\
    , .{ prefix, prefix, prefix });
}

test "extractTemplatePlaceholders parses unique sorted placeholders and escapes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const empty = try extractTemplatePlaceholders(a, "Hello {{world}}!");
    try std.testing.expectEqual(@as(usize, 0), empty.len);

    const single = try extractTemplatePlaceholders(a, "Pickup Counter for {user}");
    try std.testing.expectEqual(@as(usize, 1), single.len);
    try std.testing.expectEqualStrings("user", single[0]);

    const multi = try extractTemplatePlaceholders(a, "{b} and {a} and again {b} with {{escaped}}");
    try std.testing.expectEqual(@as(usize, 2), multi.len);
    try std.testing.expectEqualStrings("a", multi[0]);
    try std.testing.expectEqualStrings("b", multi[1]);
}

test "extractTemplatePlaceholders rejects malformed templates" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try std.testing.expectError(error.UnclosedOrEmptyPlaceholder, extractTemplatePlaceholders(a, "Hi {user"));
    try std.testing.expectError(error.UnclosedOrEmptyPlaceholder, extractTemplatePlaceholders(a, "Hi {}"));
    try std.testing.expectError(error.UnmatchedCloseBrace, extractTemplatePlaceholders(a, "Hi user}"));
    try std.testing.expectError(error.NestedOpenBrace, extractTemplatePlaceholders(a, "Hi {a{b}}"));
    try std.testing.expectError(error.InvalidPlaceholderName, extractTemplatePlaceholders(a, "Hi {bad name}"));
}

test "placeholdersEqual detects cross-locale placeholder drift" {
    const en = [_][]const u8{ "count", "user" };
    const fr_ok = [_][]const u8{ "count", "user" };
    const fr_bad = [_][]const u8{ "count", "utilisateur" };
    try std.testing.expect(placeholdersEqual(&en, &fr_ok));
    try std.testing.expect(!placeholdersEqual(&en, &fr_bad));
}
