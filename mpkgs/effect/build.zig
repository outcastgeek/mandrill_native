//! Effect-local compiler checks and optional pattern archive.
const std = @import("std");
const native_build = @import("native_build");

/// Register the optional Rust pattern backend in the root multi-package build.
pub fn addPatternBackend(b: *std.Build, comptime mojo: type, comptime rust: type) void {
    const src_dir = std.fs.path.dirname(@src().file) orelse @panic("Missing effect source directory");
    const support_dir = b.root.joinString(b.allocator, "native_build") catch @panic("out of memory");
    const step = b.step("effect-pattern-backend", "Build the optional Effect static pattern backend");
    const selected = b.option([]const u8, "effect-pattern-target", "Target name for effect-pattern-backend (default: host)");
    var matched = false;
    const host = b.graph.host;
    for (mojo.default_targets) |spec| {
        const query = std.Target.Query.parse(.{ .arch_os_abi = spec.zig_triple }) catch
            std.debug.panic("Invalid Zig target: {s}", .{spec.zig_triple});
        const resolved = b.resolveTargetQuery(query);
        if (resolved.result.os.tag == .maccatalyst) continue;
        const is_host = host.result.os.tag == resolved.result.os.tag and
            host.result.cpu.arch == resolved.result.cpu.arch and
            host.result.abi == resolved.result.abi;
        if (selected) |name| {
            if (!std.mem.eql(u8, name, spec.name)) continue;
        } else if (!is_host) continue;
        matched = true;
        const context = rust.createWithSupport(b, if (is_host) host else resolved, .debug, b.graph.cwdRelativePath(support_dir));
        const backend = rust.addLibrary(context, .{
            .name = "effect-pattern-backend",
            .project_dir = ".",
            .manifest_name = b.pathJoin(&.{ src_dir, "rust/pattern/Cargo.toml" }),
            .crate_name = "mojo_effect_pattern",
            .cargo_args = &.{"--offline"},
        });
        const install = b.addInstallFile(backend.archive, b.fmt("{s}/libmojo_effect_pattern.a", .{spec.name}));
        step.dependOn(&install.step);
    }
    if (!matched) {
        const fail = b.addFail(b.fmt("Unsupported effect-pattern-target: '{s}'", .{selected orelse "host"}));
        step.dependOn(&fail.step);
    }
}

pub fn build(b: *std.Build) void {
    addConsumerChecks(b) catch |err| @panic(@errorName(err));
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const support = b.dependency("native_build", .{});
    const context = native_build.rust.createWithSupport(b, target, optimize, support.path(""));
    const backend = native_build.rust.addLibrary(context, .{
        .name = "effect-pattern-backend",
        .project_dir = ".",
        .manifest_name = "rust/pattern/Cargo.toml",
        .crate_name = "mojo_effect_pattern",
        .cargo_args = &.{"--offline"},
    });
    const install = b.addInstallFile(backend.archive, "native/libmojo_effect_pattern.a");
    const step = b.step("pattern-backend", "Build the selected target's static pattern backend");
    step.dependOn(&install.step);
}

const SourceEntry = struct {
    path: []const u8,
    text: []const u8,
};

// Discovery is configuration-only. These steps invoke the compiler with object
// emission; no consumer, probe, compiler harness, or example is ever executed.
fn addConsumerChecks(b: *std.Build) !void {
    const sources = b.step("check-sources", "Compile positive test sources, helpers and compiler fixtures to cached objects");
    const examples = b.step("check-examples", "Compile all positive example sources to cached objects");
    const integration = b.step("check-integration", "Compile integration consumers to cached objects");
    const selected = b.option([]const u8, "check-source", "Compile only this Effect-relative positive source path");
    const mojo_exe = b.option([]const u8, "mojo", "Mojo compiler executable") orelse "mojo";
    const mojo_threads = native_build.mojo.resolveMojoThreads(b, native_build.mojo.default_mojo_threads);
    const package_dir = absolutePath(b, "../../dist/mojo");
    const effect_mojoc = b.graph.cwdRelativePath(absolutePath(b, "../../dist/mojo/effect.mojoc"));

    var consumers: std.ArrayList([]const u8) = .empty;
    var entries: std.ArrayList(SourceEntry) = .empty;
    var by_path = std.StringHashMap(usize).init(b.allocator);
    var helper_dirs: std.ArrayList([]const u8) = .empty;
    for (module_helpers) |helper| {
        const dirname = std.fs.path.dirname(helper).?;
        var present = false;
        for (helper_dirs.items) |existing| if (std.mem.eql(u8, existing, dirname)) {
            present = true;
            break;
        };
        if (!present) try helper_dirs.append(b.allocator, dirname);
    }
    for ([_][]const u8{ "tests", "examples" }) |root| {
        const directory = try b.root.openDir(b.graph.io, root, .{ .iterate = true });
        defer directory.close(b.graph.io);
        b.dependOnDirectoryContents(b.path(root));
        var walker = try directory.walk(b.allocator);
        defer walker.deinit();
        while (try walker.next(b.graph.io)) |entry| {
            const path = b.fmt("{s}/{s}", .{ root, entry.path });
            if (entry.kind == .directory) {
                b.dependOnDirectoryContents(b.path(path));
                continue;
            }
            if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, ".mojo")) continue;
            const text = try directory.readFileAlloc(b.graph.io, entry.path, b.allocator, .unlimited);
            // Contents affect classification and local import resolution.
            b.dependOnFileContents(b.path(path));
            const idx = entries.items.len;
            try entries.append(b.allocator, .{ .path = path, .text = text });
            try by_path.put(path, idx);
            if (isRejected(path, text)) continue;
            try consumers.append(b.allocator, path);
        }
    }
    std.mem.sort([]const u8, consumers.items, {}, struct {
        fn lessThan(_: void, lhs: []const u8, rhs: []const u8) bool {
            return std.mem.lessThan(u8, lhs, rhs);
        }
    }.lessThan);

    var found = selected == null;
    for (consumers.items) |path| {
        if (selected) |wanted| if (!std.mem.eql(u8, wanted, path)) continue;
        found = true;
        const is_gpu_source = std.mem.startsWith(u8, path, "tests/gpu/") or std.mem.indexOf(u8, path, "gpu") != null;
        const command = b.addSystemCommand(&.{ mojo_exe, "build" });
        if (!is_gpu_source) {
            command.addArgs(&.{ "--target-accelerator", "none" });
        }
        command.addArgs(&.{ "--num-threads", mojo_threads, "-O0", "--emit", "object", "-I", package_dir });
        command.setCwd(b.path("."));
        command.addFileInput(effect_mojoc);

        // Build the exact `-I` search directory list for this consumer so we track ONLY
        // its transitive local imports rather than all unrelated test/example files (O(N) vs O(N^2)).
        var search_dirs: std.ArrayList([]const u8) = .empty;
        defer search_dirs.deinit(b.allocator);

        var ancestor = std.fs.path.dirname(path).?;
        while (true) {
            command.addArgs(&.{ "-I", absolutePath(b, ancestor) });
            try search_dirs.append(b.allocator, ancestor);
            if (std.mem.eql(u8, ancestor, "tests") or std.mem.eql(u8, ancestor, "examples")) break;
            ancestor = std.fs.path.dirname(ancestor).?;
        }
        const shared_roots = [_][]const u8{ "examples", "tests/rpc", "tests/persistence", "tests/workflow", "tests/cache" };
        for (shared_roots) |sr| {
            command.addArgs(&.{ "-I", absolutePath(b, sr) });
            try search_dirs.append(b.allocator, sr);
        }
        if (std.mem.startsWith(u8, path, "tests/native/")) {
            command.addArgs(&.{ "-I", absolutePath(b, ".") });
            try search_dirs.append(b.allocator, ".");
            if (b.root.access(b.graph.io, "native.mojo", .{})) |_| {
                command.addFileInput(b.path("native.mojo"));
            } else |_| {}
        }
        for (helper_dirs.items) |dirname| {
            command.addArgs(&.{ "-I", absolutePath(b, dirname) });
            try search_dirs.append(b.allocator, dirname);
        }

        // Transitively add only the local `.mojo` files actually imported by `path`.
        try addTransitiveLocalImports(b, command, path, search_dirs.items, entries.items, &by_path);

        command.addFileArg(b.path(path));
        command.addArg("-o");
        // Every compiler invocation owns its output path in Zig's Run cache.
        _ = command.addOutputFileArg(b.fmt("{s}.o", .{std.fs.path.stem(path)}));
        const step = if (std.mem.startsWith(u8, path, "examples/")) examples else sources;
        step.dependOn(&command.step);
        if (std.mem.startsWith(u8, path, "tests/integration/")) integration.dependOn(&command.step);
    }
    if (!found) {
        const fail = b.addFail(b.fmt("check-source is not a discovered positive source: {s}", .{selected.?}));
        sources.dependOn(&fail.step);
        examples.dependOn(&fail.step);
    }
}

fn addTransitiveLocalImports(
    b: *std.Build,
    command: *std.Build.Step.Run,
    root_path: []const u8,
    search_dirs: []const []const u8,
    entries: []const SourceEntry,
    by_path: *const std.StringHashMap(usize),
) !void {
    const root_idx = by_path.get(root_path) orelse return;
    var visited = std.AutoHashMap(usize, void).init(b.allocator);
    defer visited.deinit();
    var queue: std.ArrayList(usize) = .empty;
    defer queue.deinit(b.allocator);

    try visited.put(root_idx, {});
    try queue.append(b.allocator, root_idx);

    var head: usize = 0;
    while (head < queue.items.len) : (head += 1) {
        const cur = entries[queue.items[head]];
        var lines = std.mem.splitScalar(u8, cur.text, '\n');
        while (lines.next()) |raw_line| {
            const line = std.mem.trimStart(u8, raw_line, " \t");
            if (std.mem.startsWith(u8, line, "from ")) {
                const rest = std.mem.trimStart(u8, line["from ".len..], " \t");
                if (extractModuleRoot(rest)) |mod_name| {
                    try resolveLocalModule(b, command, cur.path, mod_name, search_dirs, entries, by_path, &visited, &queue);
                }
            } else if (std.mem.startsWith(u8, line, "import ")) {
                var parts = std.mem.splitScalar(u8, line["import ".len..], ',');
                while (parts.next()) |part| {
                    const trimmed = std.mem.trimStart(u8, part, " \t");
                    if (extractModuleRoot(trimmed)) |mod_name| {
                        try resolveLocalModule(b, command, cur.path, mod_name, search_dirs, entries, by_path, &visited, &queue);
                    }
                }
            }
        }
    }
}

fn extractModuleRoot(raw: []const u8) ?[]const u8 {
    // Strip leading relative dots (e.g. `.support`) and optional Mojo keyword backticks (`` `await` ``).
    const no_dots = std.mem.trimStart(u8, raw, ".");
    if (no_dots.len == 0) return null;
    if (no_dots[0] == '`') {
        const end = std.mem.indexOfScalarPos(u8, no_dots, 1, '`') orelse return null;
        if (end <= 1) return null;
        return no_dots[1..end];
    }
    var len: usize = 0;
    while (len < no_dots.len) : (len += 1) {
        const ch = no_dots[len];
        const ok = std.ascii.isAlphanumeric(ch) or ch == '_';
        if (!ok) break;
    }
    if (len == 0) return null;
    return no_dots[0..len];
}

fn resolveLocalModule(
    b: *std.Build,
    command: *std.Build.Step.Run,
    from_path: []const u8,
    mod_name: []const u8,
    search_dirs: []const []const u8,
    entries: []const SourceEntry,
    by_path: *const std.StringHashMap(usize),
    visited: *std.AutoHashMap(usize, void),
    queue: *std.ArrayList(usize),
) !void {
    // Skip standard/workspace packages resolved via dist/mojo or Mojo stdlib.
    if (std.mem.eql(u8, mod_name, "effect") or
        std.mem.eql(u8, mod_name, "std") or
        std.mem.eql(u8, mod_name, "testing") or
        std.mem.eql(u8, mod_name, "max") or
        std.mem.eql(u8, mod_name, "sys") or
        std.mem.eql(u8, mod_name, "memory") or
        std.mem.eql(u8, mod_name, "collections") or
        std.mem.eql(u8, mod_name, "os") or
        std.mem.eql(u8, mod_name, "time") or
        std.mem.eql(u8, mod_name, "math") or
        std.mem.eql(u8, mod_name, "gpu") or
        std.mem.eql(u8, mod_name, "python"))
    {
        return;
    }

    // Check importer's own directory first, then the consumer's ordered `-I` search roots.
    const own_dir = std.fs.path.dirname(from_path) orelse ".";
    if (try enqueueModuleInDir(b, command, own_dir, mod_name, entries, by_path, visited, queue)) return;
    for (search_dirs) |dir| {
        if (try enqueueModuleInDir(b, command, dir, mod_name, entries, by_path, visited, queue)) return;
    }
}

fn enqueueModuleInDir(
    b: *std.Build,
    command: *std.Build.Step.Run,
    dir: []const u8,
    mod_name: []const u8,
    entries: []const SourceEntry,
    by_path: *const std.StringHashMap(usize),
    visited: *std.AutoHashMap(usize, void),
    queue: *std.ArrayList(usize),
) !bool {
    const file_candidate = if (std.mem.eql(u8, dir, "."))
        b.fmt("{s}.mojo", .{mod_name})
    else
        b.fmt("{s}/{s}.mojo", .{ dir, mod_name });
    if (by_path.get(file_candidate)) |idx| {
        if (!visited.contains(idx)) {
            try visited.put(idx, {});
            try queue.append(b.allocator, idx);
            command.addFileInput(b.path(entries[idx].path));
        }
        return true;
    }
    const pkg_init = if (std.mem.eql(u8, dir, "."))
        b.fmt("{s}/__init__.mojo", .{mod_name})
    else
        b.fmt("{s}/{s}/__init__.mojo", .{ dir, mod_name });
    if (by_path.contains(pkg_init)) {
        const prefix = if (std.mem.eql(u8, dir, "."))
            b.fmt("{s}/", .{mod_name})
        else
            b.fmt("{s}/{s}/", .{ dir, mod_name });
        for (entries, 0..) |entry, idx| {
            if (std.mem.startsWith(u8, entry.path, prefix)) {
                if (!visited.contains(idx)) {
                    try visited.put(idx, {});
                    try queue.append(b.allocator, idx);
                    command.addFileInput(b.path(entry.path));
                }
            }
        }
        return true;
    }
    return false;
}

fn hasComment(text: []const u8, marker: []const u8) bool {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, std.mem.trimStart(u8, line, " \t"), marker)) return true;
    }
    return false;
}

fn isRejected(path: []const u8, text: []const u8) bool {
    if (hasComment(text, "# expected-error:") or hasComment(text, "# compiler-expect: failure")) return true;
    if (hasComment(text, "# compiler-expect: success")) return false;
    return std.mem.indexOf(u8, path, "/negative/") != null or
        std.mem.indexOf(u8, path, "/negatives/") != null or
        std.mem.indexOf(u8, path, "/fail/") != null or
        std.mem.indexOf(u8, std.fs.path.stem(path), "_rejected") != null;
}

// Additional shared import roots for recipes and fixture helpers. These
// modules are also compiled as objects even though they have no main. Package
// modules and native.mojo use the existing package/library build.
const module_helpers = [_][]const u8{
    "tests/cache/support.mojo",
    "tests/dependency_cache/support.mojo",
    "tests/http/effects_support.mojo",
    "tests/scope/policy.mojo",
    "tests/semaphore/partitioned_support.mojo",
    "tests/weak_cache/support.mojo",
    "tests/websocket/scoped_acquisition.mojo",
    "tests/websocket/support.mojo",
};

fn absolutePath(b: *std.Build, path: []const u8) []const u8 {
    const root = std.Io.Dir.cwd().realPathFileAlloc(b.graph.io, b.root.joinString(b.allocator, "") catch @panic("OOM"), b.allocator) catch @panic("cannot resolve Effect build root");
    return b.pathResolve(&.{ root, path });
}
