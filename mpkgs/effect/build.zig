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
        });
        backend.build.has_side_effects = true;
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
    });
    // Cargo checks the adapter sources and its standalone lock on each build.
    backend.build.has_side_effects = true;
    const install = b.addInstallFile(backend.archive, "native/libmojo_effect_pattern.a");
    const step = b.step("pattern-backend", "Build the selected target's static pattern backend");
    step.dependOn(&install.step);
}

// Discovery is configuration-only. These steps invoke the compiler with object
// emission; no consumer, probe, compiler harness, or example is ever executed.
fn addConsumerChecks(b: *std.Build) !void {
    const sources = b.step("check-sources", "Compile positive test sources, helpers and compiler fixtures to cached objects");
    const examples = b.step("check-examples", "Compile all positive example sources to cached objects");
    const integration = b.step("check-integration", "Compile integration consumers to cached objects");
    const selected = b.option([]const u8, "check-source", "Compile only this Effect-relative positive source path");
    const mojo = b.option([]const u8, "mojo", "Mojo compiler executable") orelse "mojo";
    const package_dir = absolutePath(b, "../../dist/mojo");
    var consumers: std.ArrayList([]const u8) = .empty;
    var inputs: std.ArrayList([]const u8) = .empty;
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
            // Contents affect classification as well as the compiler's cache key.
            b.dependOnFileContents(b.path(path));
            try inputs.append(b.allocator, path);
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
        const command = b.addSystemCommand(&.{ mojo, "build", "--num-threads", "1", "-O0", "--emit", "object", "-I", package_dir });
        command.setCwd(b.path("."));
        command.addFileInput(b.graph.cwdRelativePath(absolutePath(b, "../../dist/mojo/effect.mojoc")));
        // Resolve sibling imports first. Shared recipes and fixture helpers are
        // explicit include roots; the package itself always comes from dist.
        var ancestor = std.fs.path.dirname(path).?;
        while (true) {
            command.addArgs(&.{ "-I", absolutePath(b, ancestor) });
            if (std.mem.eql(u8, ancestor, "tests") or std.mem.eql(u8, ancestor, "examples")) break;
            ancestor = std.fs.path.dirname(ancestor).?;
        }
        command.addArgs(&.{ "-I", absolutePath(b, "examples"), "-I", absolutePath(b, "tests/rpc"), "-I", absolutePath(b, "tests/persistence"), "-I", absolutePath(b, "tests/workflow"), "-I", absolutePath(b, "tests/cache") });
        if (std.mem.startsWith(u8, path, "tests/native/")) command.addArgs(&.{ "-I", absolutePath(b, ".") });
        for (helper_dirs.items) |dirname| command.addArgs(&.{ "-I", absolutePath(b, dirname) });
        for (inputs.items) |input| command.addFileInput(b.path(input));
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
