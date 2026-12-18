//! Reusable Cargo/staticlib integration for Zig-owned programs.
//!
//! Rust libraries may import symbols exported by Zig. The final Zig link owns
//! symbol resolution, so Rust -> Zig -> Rust call chains require no special
//! trampoline and have no build-system depth limit.

const std = @import("std");

pub const Context = struct {
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    support_dir: std.Build.LazyPath,
    cargo_exe: []const u8,
    rustup_exe: []const u8,
    android_ndk: ?[]const u8,
    android_api: u16,
};

pub const ArtifactKind = enum {
    staticlib,
    cdylib,
};

pub const LibraryOptions = struct {
    /// Stable build-graph name. It need not match the Cargo package name.
    name: []const u8,
    /// Directory containing Cargo.toml, relative to the build root.
    project_dir: []const u8,
    /// Generated/staged projects retain build-graph dependencies.
    project_path: ?std.Build.LazyPath = null,
    /// Rust crate name as emitted on disk (`-` normalized to `_`).
    crate_name: []const u8,
    /// Output artifact kind: `.staticlib` (`lib<crate>.a`) or `.cdylib` (`lib<crate>.{dylib,so}` / `<crate>.dll`).
    kind: ArtifactKind = .staticlib,
    manifest_name: []const u8 = "Cargo.toml",
    features: []const []const u8 = &.{},
    no_default_features: bool = false,
    cargo_args: []const []const u8 = &.{},
    /// Select an already-installed toolchain without rustup's implicit install
    /// behavior when a rust-toolchain file is encountered by the cargo shim.
    toolchain: ?[]const u8 = null,
    /// Track Cargo.toml, Cargo.lock, build.rs, src/**, and transitive workspace path
    /// dependencies as Zig build inputs so unchanged Rust crates skip spawning Cargo.
    /// Set to false only when sources are generated outside Zig's dependency graph.
    track_inputs: bool = true,
};

pub const WorkspacePackageOptions = struct {
    /// Stable build-graph name. It need not match the Cargo package name.
    name: []const u8,
    /// Cargo workspace package name passed to `--package` (e.g. "mojo-effect-bundle", "mandrill-comptime").
    package: []const u8,
    /// Rust library crate name as emitted on disk (`-` normalized to `_`), e.g. "mojo_effect_bundle" or "mandrill_comptime_v1".
    crate_name: []const u8,
    /// Package directory relative to the Cargo workspace root (e.g. "crates/mojo_effect_bundle", "crates/mandrill_comptime").
    package_dir: []const u8,
    /// Output artifact kind: `.staticlib` (`lib<crate>.a`) or `.cdylib` (`lib<crate>.{dylib,so}` / `<crate>.dll`).
    kind: ArtifactKind = .staticlib,
    features: []const []const u8 = &.{},
    no_default_features: bool = false,
    cargo_args: []const []const u8 = &.{"--offline"},
    /// Select an already-installed toolchain without rustup's implicit install
    /// behavior when a rust-toolchain file is encountered by the cargo shim.
    toolchain: ?[]const u8 = null,
    /// Track workspace Cargo.toml, Cargo.lock, package Cargo.toml, build.rs, src/**,
    /// and transitive workspace path dependencies so unchanged packages skip spawning Cargo.
    track_inputs: bool = true,
};

pub const Library = struct {
    name: []const u8,
    rust_target: []const u8,
    /// Basename of the emitted artifact (e.g. `libmojo_effect_bundle.a` or `libmandrill_comptime_v1.dylib`).
    filename: []const u8,
    /// Emitted artifact path (`.a` for staticlib, `.dylib`/`.so`/`.dll` for cdylib).
    archive: std.Build.LazyPath,
    build: *std.Build.Step.Run,
    context: Context,

    /// Attach the Rust archive and its platform runtime dependencies to any
    /// Zig compile artifact. Zig callbacks referenced by Rust are resolved by
    /// the final link.
    pub fn link(self: Library, artifact: *std.Build.Step.Compile) void {
        artifact.step.dependOn(&self.build.step);
        if (self.linkModule(artifact.root_module)) |libc| artifact.setLibCFile(libc);
    }
    /// Imported modules propagate their archive, generated-path dependencies,
    /// and system libraries to each consumer. Android's artifact-level libc
    /// file is returned for the final compile step to attach.
    pub fn linkModule(self: Library, module: *std.Build.Module) ?std.Build.LazyPath {
        module.addObjectFile(self.archive);
        return linkRuntimeModule(self.context, module);
    }
};

pub fn create(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
) Context {
    return createWithSupport(b, target, optimize, b.path("native_build"));
}

pub fn createWithSupport(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize, support_dir: std.Build.LazyPath) Context {
    return .{
        .b = b,
        .support_dir = support_dir,
        .target = target,
        .optimize = optimize,
        .cargo_exe = sharedStringOption(b, "cargo", "Path to Cargo") orelse "cargo",
        .rustup_exe = sharedStringOption(b, "rustup", "Path to rustup") orelse "rustup",
        .android_ndk = sharedStringOption(b, "android-ndk", "Android NDK root used by Rust and Zig"),
        .android_api = sharedU16Option(b, "android-api", "Android API level (minimum 24)") orelse 24,
    };
}

fn sharedStringOption(b: *std.Build, name: []const u8, description: []const u8) ?[]const u8 {
    if (!b.available_options_map.contains(name)) {
        return b.option([]const u8, name, description);
    }
    const provided = b.user_input_options.get(name) orelse return null;
    return switch (provided) {
        .scalar => |value| value,
        else => null,
    };
}

fn sharedU16Option(b: *std.Build, name: []const u8, description: []const u8) ?u16 {
    if (!b.available_options_map.contains(name)) {
        return b.option(u16, name, description);
    }
    const provided = b.user_input_options.get(name) orelse return null;
    return switch (provided) {
        .scalar => |value| std.fmt.parseInt(u16, value, 10) catch null,
        else => null,
    };
}

pub fn artifactFilename(
    b: *std.Build,
    target: std.Target,
    crate_name: []const u8,
    kind: ArtifactKind,
) []const u8 {
    const ident = normalizeCrateName(b, crate_name);
    return switch (kind) {
        .staticlib => b.fmt("lib{s}.a", .{ident}),
        .cdylib => switch (target.os.tag) {
            .macos, .ios => b.fmt("lib{s}.dylib", .{ident}),
            .windows => b.fmt("{s}.dll", .{ident}),
            else => b.fmt("lib{s}.so", .{ident}),
        },
    };
}

pub fn addLibrary(context: Context, options: LibraryOptions) Library {
    const b = context.b;
    const rust_target = targetTriple(context.target.result);
    const profile = if (context.optimize == .debug) "debug" else "release";
    const artifact_name = artifactFilename(b, context.target.result, options.crate_name, options.kind);
    const build_root_abs = resolveBuildRootAbs(b);
    const shared_target_dir = resolveSharedCargoTargetDir(b, build_root_abs);
    const is_host_build = isHostTarget(b.graph.host, context.target);

    const cargo = b.addSystemCommand(&.{"sh"});
    cargo.addFileArg2(context.support_dir.path(b, "cargo-build"), .{});
    cargo.addArg(context.cargo_exe);
    cargo.addDirectoryArg2(options.project_path orelse b.path(options.project_dir), .{});
    cargo.addArg(shared_target_dir);
    cargo.addDirectoryArg2(context.support_dir, .{});
    cargo.addFileArg2(.zig_exe, .{});
    cargo.addArg(rust_target);
    cargo.addArg(if (is_host_build) "" else context.target.query.zigTriple(b.allocator) catch @panic("out of memory"));
    cargo.addArg(context.rustup_exe);
    cargo.addArg(options.toolchain orelse "-");
    cargo.addArg(profile);
    cargo.addArg(artifact_name);
    const archive = cargo.addOutputFileArg(artifact_name);
    cargo.addArgs(&.{ "--manifest-path", options.manifest_name });
    if (context.optimize != .debug) cargo.addArg("--release");
    if (options.no_default_features) cargo.addArg("--no-default-features");
    if (options.features.len != 0) {
        cargo.addArg("--features");
        cargo.addArg(joinComma(b, options.features));
    }
    cargo.addArgs(options.cargo_args);

    // `cargo-build` already exports `ZIG_RUST_TARGET` and `ZIG_RUST_ZIG` from its CLI args.
    // On native host builds, keep `cargo.env_map == null` so Zig's Run cache key is 100%
    // independent of volatile parent-shell environment variables across terminals/sessions!
    if (!is_host_build) {
        cargo.setEnvironmentVariable("ZIG_RUST_TARGET", rust_target);
        cargo.setEnvironmentVariable("ZIG_RUST_ZIG", b.graph.zig_exe);
        setTargetEnvironment(context, cargo);
    }

    if (options.track_inputs and options.project_path == null) {
        const manifest_abs = b.pathResolve(&.{ build_root_abs, options.project_dir, options.manifest_name });
        if (std.fs.path.dirname(manifest_abs)) |crate_dir_abs| {
            var visited = std.StringHashMap(void).init(b.allocator);
            defer visited.deinit();
            trackRustCrateTree(b, cargo, crate_dir_abs, build_root_abs, &visited);
        } else {
            cargo.has_side_effects = true;
        }
    } else if (!options.track_inputs and options.project_path == null) {
        cargo.has_side_effects = true;
    }

    // Native Cargo build scripts and proc macros must use the host linker.
    // The target-specific Zig linker is only required for cross compilation.
    return .{
        .name = options.name,
        .rust_target = rust_target,
        .filename = artifact_name,
        .archive = archive,
        .build = cargo,
        .context = context,
    };
}

/// Build a member package from the unified root Rust Cargo workspace (`--package <pkg>`).
/// Works identically from the workspace root `build.zig` and from nested `mpkgs/*` or `examples/*` builds.
pub fn addWorkspacePackage(context: Context, options: WorkspacePackageOptions) Library {
    const b = context.b;
    const rust_target = targetTriple(context.target.result);
    const profile = if (context.optimize == .debug) "debug" else "release";
    const artifact_name = artifactFilename(b, context.target.result, options.crate_name, options.kind);
    const build_root_abs = resolveBuildRootAbs(b);
    const ws_root_abs = resolveWorkspaceRootAbs(b, build_root_abs) orelse build_root_abs;
    const shared_target_dir = b.pathResolve(&.{ ws_root_abs, "target" });
    const is_host_build = isHostTarget(b.graph.host, context.target);
    const ws_dir_lp: std.Build.LazyPath = if (std.mem.eql(u8, ws_root_abs, build_root_abs))
        b.path(".")
    else
        b.graph.cwdRelativePath(ws_root_abs);

    const cargo = b.addSystemCommand(&.{"sh"});
    cargo.addFileArg2(context.support_dir.path(b, "cargo-build"), .{});
    cargo.addArg(context.cargo_exe);
    cargo.addDirectoryArg2(ws_dir_lp, .{});
    cargo.addArg(shared_target_dir);
    cargo.addDirectoryArg2(context.support_dir, .{});
    cargo.addFileArg2(.zig_exe, .{});
    cargo.addArg(rust_target);
    cargo.addArg(if (is_host_build) "" else context.target.query.zigTriple(b.allocator) catch @panic("out of memory"));
    cargo.addArg(context.rustup_exe);
    cargo.addArg(options.toolchain orelse "-");
    cargo.addArg(profile);
    cargo.addArg(artifact_name);
    const artifact = cargo.addOutputFileArg(artifact_name);
    cargo.addArgs(&.{ "--manifest-path", "Cargo.toml", "--package", options.package });
    if (context.optimize != .debug) cargo.addArg("--release");
    if (options.no_default_features) cargo.addArg("--no-default-features");
    if (options.features.len != 0) {
        cargo.addArg("--features");
        cargo.addArg(joinComma(b, options.features));
    }
    cargo.addArgs(options.cargo_args);

    if (!is_host_build) {
        cargo.setEnvironmentVariable("ZIG_RUST_TARGET", rust_target);
        cargo.setEnvironmentVariable("ZIG_RUST_ZIG", b.graph.zig_exe);
        setTargetEnvironment(context, cargo);
    }

    if (options.track_inputs) {
        var visited = std.StringHashMap(void).init(b.allocator);
        defer visited.deinit();
        const pkg_dir_abs = b.pathResolve(&.{ ws_root_abs, options.package_dir });
        trackRustCrateTree(b, cargo, pkg_dir_abs, build_root_abs, &visited);
        trackWorkspaceRootPathDeps(b, cargo, ws_root_abs, build_root_abs, &visited);
    } else {
        cargo.has_side_effects = true;
    }

    return .{
        .name = options.name,
        .rust_target = rust_target,
        .filename = artifact_name,
        .archive = artifact,
        .build = cargo,
        .context = context,
    };
}

fn isHostTarget(host: std.Build.ResolvedTarget, selected: std.Build.ResolvedTarget) bool {
    if (selected.query.isNative()) return true;
    return host.result.os.tag == selected.result.os.tag and
        host.result.cpu.arch == selected.result.cpu.arch and
        host.result.abi == selected.result.abi;
}

fn resolveBuildRootAbs(b: *std.Build) []const u8 {
    return std.Io.Dir.cwd().realPathFileAlloc(
        b.graph.io,
        b.root.joinString(b.allocator, "") catch @panic("out of memory"),
        b.allocator,
    ) catch @panic("cannot resolve build root for native_build.rust");
}

/// Find the workspace root containing both `Cargo.toml` and `pixi.toml` so every Zig build
/// and CLI `cargo` invocation shares one compiled dependency target directory (`<root>/target`).
pub fn resolveWorkspaceRootAbs(b: *std.Build, start_abs: []const u8) ?[]const u8 {
    var cursor = start_abs;
    var depth: usize = 0;
    while (depth < 8) : (depth += 1) {
        const cargo_toml = b.pathResolve(&.{ cursor, "Cargo.toml" });
        const pixi_toml = b.pathResolve(&.{ cursor, "pixi.toml" });
        const has_cargo = if (std.Io.Dir.accessAbsolute(b.graph.io, cargo_toml, .{})) |_| true else |_| false;
        const has_pixi = if (std.Io.Dir.accessAbsolute(b.graph.io, pixi_toml, .{})) |_| true else |_| false;
        if (has_cargo and has_pixi) return cursor;
        const parent = std.fs.path.dirname(cursor) orelse break;
        if (std.mem.eql(u8, parent, cursor)) break;
        cursor = parent;
    }
    return null;
}

pub fn resolveSharedCargoTargetDir(b: *std.Build, build_root_abs: []const u8) []const u8 {
    if (resolveWorkspaceRootAbs(b, build_root_abs)) |ws_root| {
        return b.pathResolve(&.{ ws_root, "target" });
    }
    return b.pathResolve(&.{ build_root_abs, ".zig-cache", "cargo-target" });
}

fn isIgnoredRustDir(name: []const u8) bool {
    return std.mem.eql(u8, name, "target") or
        std.mem.eql(u8, name, ".zig-cache") or
        std.mem.eql(u8, name, "zig-out") or
        std.mem.eql(u8, name, ".pixi") or
        std.mem.eql(u8, name, ".git") or
        std.mem.eql(u8, name, "node_modules");
}

fn isTrackedRustSourceFile(name: []const u8) bool {
    return std.mem.endsWith(u8, name, ".rs") or
        std.mem.endsWith(u8, name, ".c") or
        std.mem.endsWith(u8, name, ".cc") or
        std.mem.endsWith(u8, name, ".cpp") or
        std.mem.endsWith(u8, name, ".h") or
        std.mem.endsWith(u8, name, ".hpp") or
        std.mem.endsWith(u8, name, ".S") or
        std.mem.endsWith(u8, name, ".s") or
        std.mem.endsWith(u8, name, ".sql") or
        std.mem.endsWith(u8, name, ".toml") or
        std.mem.endsWith(u8, name, ".json") or
        std.mem.endsWith(u8, name, ".xml");
}

fn trackDirFilesRecursive(b: *std.Build, cmd: *std.Build.Step.Run, dir_abs: []const u8) void {
    var dir = std.Io.Dir.openDirAbsolute(b.graph.io, dir_abs, .{ .iterate = true }) catch return;
    defer dir.close(b.graph.io);
    b.dependOnDirectoryContents(b.graph.cwdRelativePath(dir_abs));
    var it = dir.iterate();
    while (it.next(b.graph.io) catch null) |entry| {
        if (entry.kind == .directory) {
            if (isIgnoredRustDir(entry.name)) continue;
            const child_abs = b.pathResolve(&.{ dir_abs, entry.name });
            trackDirFilesRecursive(b, cmd, child_abs);
        } else if (entry.kind == .file and isTrackedRustSourceFile(entry.name)) {
            const file_abs = b.pathResolve(&.{ dir_abs, entry.name });
            cmd.addFileInput(b.graph.cwdRelativePath(file_abs));
        }
    }
}

fn trackRustCrateTree(
    b: *std.Build,
    cmd: *std.Build.Step.Run,
    crate_dir_abs: []const u8,
    build_root_abs: []const u8,
    visited: *std.StringHashMap(void),
) void {
    const canon_dir = std.Io.Dir.cwd().realPathFileAlloc(b.graph.io, crate_dir_abs, b.allocator) catch crate_dir_abs;
    if (visited.contains(canon_dir)) return;
    visited.put(canon_dir, {}) catch @panic("out of memory");

    const manifest_abs = b.pathResolve(&.{ canon_dir, "Cargo.toml" });
    var dir = std.Io.Dir.openDirAbsolute(b.graph.io, canon_dir, .{}) catch {
        cmd.has_side_effects = true;
        return;
    };
    defer dir.close(b.graph.io);

    const manifest_bytes = dir.readFileAlloc(b.graph.io, "Cargo.toml", b.allocator, .unlimited) catch {
        cmd.has_side_effects = true;
        return;
    };
    const manifest_lp = b.graph.cwdRelativePath(manifest_abs);
    // `Cargo.toml` is parsed at configure time to discover transitive path dependencies.
    b.dependOnFileContents(manifest_lp);
    cmd.addFileInput(manifest_lp);

    for ([_][]const u8{ "Cargo.lock", "build.rs", "lib.rs" }) |root_file| {
        const file_abs = b.pathResolve(&.{ canon_dir, root_file });
        if (std.Io.Dir.accessAbsolute(b.graph.io, file_abs, .{})) |_| {
            cmd.addFileInput(b.graph.cwdRelativePath(file_abs));
        } else |_| {}
    }

    for ([_][]const u8{ "src", "include", "migrations", "csrc" }) |sub_name| {
        const sub_abs = b.pathResolve(&.{ canon_dir, sub_name });
        if (std.Io.Dir.accessAbsolute(b.graph.io, sub_abs, .{})) |_| {
            trackDirFilesRecursive(b, cmd, sub_abs);
        } else |_| {}
    }

    // Track transitive `path = "..."` dependencies declared in Cargo.toml.
    var uses_workspace_deps = false;
    var lines = std.mem.splitScalar(u8, manifest_bytes, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        if (std.mem.indexOf(u8, line, "workspace = true") != null or
            std.mem.indexOf(u8, line, "workspace=true") != null)
        {
            uses_workspace_deps = true;
        }
        var search_start: usize = 0;
        while (extractQuotedTomlPath(line, search_start)) |found| {
            search_start = found.next_index;
            if (found.path.len == 0) continue;
            // Skip source file targets like `path = "src/lib.rs"` (already tracked above).
            if (std.mem.endsWith(u8, found.path, ".rs")) {
                const rs_abs = b.pathResolve(&.{ canon_dir, found.path });
                if (std.Io.Dir.accessAbsolute(b.graph.io, rs_abs, .{})) |_| {
                    cmd.addFileInput(b.graph.cwdRelativePath(rs_abs));
                } else |_| {}
                continue;
            }
            const dep_abs = b.pathResolve(&.{ canon_dir, found.path });
            const dep_manifest = b.pathResolve(&.{ dep_abs, "Cargo.toml" });
            if (std.Io.Dir.accessAbsolute(b.graph.io, dep_manifest, .{})) |_| {
                trackRustCrateTree(b, cmd, dep_abs, build_root_abs, visited);
            } else |_| {}
        }
    }

    // If this crate inherits `workspace = true` deps (e.g. `sqlx = { workspace = true }`),
    // also scan the workspace root `Cargo.toml` for `[workspace.dependencies]` path crates.
    if (uses_workspace_deps) {
        if (resolveWorkspaceRootAbs(b, canon_dir) orelse resolveWorkspaceRootAbs(b, build_root_abs)) |ws_root| {
            trackWorkspaceRootPathDeps(b, cmd, ws_root, build_root_abs, visited);
        }
    }
}

fn trackWorkspaceRootPathDeps(
    b: *std.Build,
    cmd: *std.Build.Step.Run,
    ws_root_abs: []const u8,
    build_root_abs: []const u8,
    visited: *std.StringHashMap(void),
) void {
    const ws_key = b.fmt("__ws__:{s}", .{ws_root_abs});
    if (visited.contains(ws_key)) return;
    visited.put(ws_key, {}) catch @panic("out of memory");

    const ws_manifest = b.pathResolve(&.{ ws_root_abs, "Cargo.toml" });
    var dir = std.Io.Dir.openDirAbsolute(b.graph.io, ws_root_abs, .{}) catch return;
    defer dir.close(b.graph.io);
    const bytes = dir.readFileAlloc(b.graph.io, "Cargo.toml", b.allocator, .unlimited) catch return;
    const ws_lp = b.graph.cwdRelativePath(ws_manifest);
    b.dependOnFileContents(ws_lp);
    cmd.addFileInput(ws_lp);

    const ws_lock = b.pathResolve(&.{ ws_root_abs, "Cargo.lock" });
    if (std.Io.Dir.accessAbsolute(b.graph.io, ws_lock, .{})) |_| {
        cmd.addFileInput(b.graph.cwdRelativePath(ws_lock));
    } else |_| {}

    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        var search_start: usize = 0;
        while (extractQuotedTomlPath(line, search_start)) |found| {
            search_start = found.next_index;
            if (found.path.len == 0 or std.mem.endsWith(u8, found.path, ".rs")) continue;
            const dep_abs = b.pathResolve(&.{ ws_root_abs, found.path });
            const dep_manifest = b.pathResolve(&.{ dep_abs, "Cargo.toml" });
            if (std.Io.Dir.accessAbsolute(b.graph.io, dep_manifest, .{})) |_| {
                trackRustCrateTree(b, cmd, dep_abs, build_root_abs, visited);
            } else |_| {}
        }
    }
}

const ExtractedPath = struct {
    path: []const u8,
    next_index: usize,
};

fn extractQuotedTomlPath(line: []const u8, start: usize) ?ExtractedPath {
    if (start >= line.len) return null;
    const key_rel = std.mem.indexOf(u8, line[start..], "path") orelse return null;
    const key_idx = start + key_rel;
    if (key_idx > 0) {
        const prev = line[key_idx - 1];
        if (std.ascii.isAlphanumeric(prev) or prev == '_' or prev == '-') {
            return extractQuotedTomlPath(line, key_idx + 4);
        }
    }
    var i = key_idx + 4;
    while (i < line.len and (line[i] == ' ' or line[i] == '\t')) : (i += 1) {}
    if (i >= line.len or line[i] != '=') {
        return extractQuotedTomlPath(line, key_idx + 4);
    }
    i += 1;
    while (i < line.len and (line[i] == ' ' or line[i] == '\t')) : (i += 1) {}
    if (i >= line.len or (line[i] != '"' and line[i] != '\'')) {
        return extractQuotedTomlPath(line, i);
    }
    const quote = line[i];
    i += 1;
    const val_start = i;
    while (i < line.len and line[i] != quote) : (i += 1) {}
    if (i >= line.len) return null;
    return .{
        .path = line[val_start..i],
        .next_index = i + 1,
    };
}
/// Keep CMake and Cargo compiler wrappers on the final Zig target's SDK and
/// deployment settings, including C build scripts invoked by Rust crates.
pub fn setTargetEnvironment(context: Context, command: *std.Build.Step.Run) void {
    const b = context.b;
    command.setEnvironmentVariable("ZIG_RUST_ANDROID_API", b.fmt("{d}", .{context.android_api}));
    if (context.android_ndk) |ndk| command.setEnvironmentVariable("ZIG_RUST_ANDROID_NDK", ndk);
    if (!isHostTarget(b.graph.host, context.target)) {
        switch (context.target.result.os.tag) {
            .macos, .ios => |tag| {
                const version = context.target.result.os.version_range.semver.min;
                const deployment = b.fmt("{d}.{d}.{d}", .{ version.major, version.minor, version.patch });
                command.setEnvironmentVariable("ZIG_RUST_APPLE_DEPLOYMENT_TARGET", deployment);
                command.setEnvironmentVariable(if (tag == .macos) "MACOSX_DEPLOYMENT_TARGET" else "IPHONEOS_DEPLOYMENT_TARGET", deployment);
            },
            else => {},
        }
    }
}

pub fn addTargetInstallStep(context: Context, name: []const u8) *std.Build.Step {
    const rust_target = targetTriple(context.target.result);
    const command = context.b.addSystemCommand(&.{ context.rustup_exe, "target", "add", rust_target });
    const step = context.b.step(name, "Install the selected Rust standard-library target through rustup");
    step.dependOn(&command.step);
    return step;
}

pub fn targetTriple(target: std.Target) []const u8 {
    return switch (target.os.tag) {
        .linux => switch (target.cpu.arch) {
            .x86_64 => if (target.abi == .android) "x86_64-linux-android" else if (target.abi == .musl) "x86_64-unknown-linux-musl" else "x86_64-unknown-linux-gnu",
            .aarch64 => if (target.abi == .android) "aarch64-linux-android" else if (target.abi == .musl) "aarch64-unknown-linux-musl" else "aarch64-unknown-linux-gnu",
            else => @panic("Rust integration supports x86_64 and aarch64 Linux targets"),
        },
        .windows => switch (target.cpu.arch) {
            .x86_64 => "x86_64-pc-windows-gnu",
            .aarch64 => "aarch64-pc-windows-gnullvm",
            else => @panic("Rust integration supports x86_64 and aarch64 Windows targets"),
        },
        .macos => switch (target.cpu.arch) {
            .x86_64 => "x86_64-apple-darwin",
            .aarch64 => "aarch64-apple-darwin",
            else => @panic("Rust integration supports x86_64 and aarch64 macOS targets"),
        },
        .ios => switch (target.cpu.arch) {
            .x86_64 => "x86_64-apple-ios",
            .aarch64 => if (target.abi == .simulator) "aarch64-apple-ios-sim" else "aarch64-apple-ios",
            else => @panic("Rust integration supports x86_64 and aarch64 iOS targets"),
        },
        else => @panic("unsupported Rust target OS"),
    };
}

pub fn addRuntimeLinkArgs(context: Context, command: *std.Build.Step.Run) void {
    switch (context.target.result.os.tag) {
        .linux => if (context.target.result.abi == .android)
            command.addArgs(&.{ "-lc", "-lm", "-ldl", "-llog" })
        else
            command.addArgs(&.{ "-lc", "-lm", "-lpthread", "-ldl", "-lunwind" }),
        .windows => command.addArgs(&.{ "-lkernel32", "-lws2_32", "-luserenv", "-lunwind", "-lc" }),
        .macos => command.addArgs(&.{"-lc"}),
        .ios => command.addArgs(&.{"-lSystem"}),
        else => command.addArgs(&.{"-lc"}),
    }
}

fn linkRuntimeModule(context: Context, module: *std.Build.Module) ?std.Build.LazyPath {
    var libc_file: ?std.Build.LazyPath = null;
    switch (context.target.result.os.tag) {
        .linux => if (context.target.result.abi == .android) {
            libc_file = configureAndroidModule(context, module);
            module.linkSystemLibrary("c", .{});
            module.linkSystemLibrary("m", .{});
            module.linkSystemLibrary("dl", .{});
            module.linkSystemLibrary("log", .{});
        } else {
            module.linkSystemLibrary("c", .{});
            module.linkSystemLibrary("m", .{});
            module.linkSystemLibrary("pthread", .{});
            module.linkSystemLibrary("dl", .{});
            module.linkSystemLibrary("unwind", .{});
        },
        .windows => {
            module.linkSystemLibrary("kernel32", .{});
            module.linkSystemLibrary("ws2_32", .{});
            module.linkSystemLibrary("userenv", .{});
            module.linkSystemLibrary("unwind", .{});
            module.linkSystemLibrary("c", .{});
        },
        .macos => module.linkSystemLibrary("c", .{}),
        .ios => {
            configureIosModule(context, module);
            module.linkSystemLibrary("System", .{});
        },
        else => module.linkSystemLibrary("c", .{}),
    }
    return libc_file;
}

fn configureAndroidModule(context: Context, module: *std.Build.Module) std.Build.LazyPath {
    const b = context.b;
    const ndk = context.android_ndk orelse @panic("Android Rust targets require -Dandroid-ndk=/absolute/path/to/ndk");
    if (context.android_api < 24) @panic("Android Rust targets require -Dandroid-api=24 or newer");
    const host = switch (@import("builtin").os.tag) {
        .macos => "darwin-x86_64",
        .linux => if (@import("builtin").cpu.arch == .aarch64) "linux-aarch64" else "linux-x86_64",
        else => @panic("Android NDK integration requires a macOS or Linux host"),
    };
    const arch = switch (context.target.result.cpu.arch) {
        .x86_64 => "x86_64-linux-android",
        .aarch64 => "aarch64-linux-android",
        else => unreachable,
    };
    const sysroot = b.fmt("{s}/toolchains/llvm/prebuilt/{s}/sysroot", .{ ndk, host });
    const include = b.fmt("{s}/usr/include", .{sysroot});
    const sys_include = b.fmt("{s}/usr/include/{s}", .{ sysroot, arch });
    const crt = b.fmt("{s}/usr/lib/{s}/{d}", .{ sysroot, arch, context.android_api });
    const files = b.addWriteFiles();
    const libc_file = files.add("android-libc.txt", b.fmt(
        "include_dir={s}\nsys_include_dir={s}\ncrt_dir={s}\nmsvc_lib_dir=\nkernel32_lib_dir=\ngcc_dir=\n",
        .{ include, sys_include, crt },
    ));
    module.addSystemIncludePath(b.graph.cwdRelativePath(include));
    module.addSystemIncludePath(b.graph.cwdRelativePath(sys_include));
    module.addLibraryPath(b.graph.cwdRelativePath(crt));

    const clang_root = b.fmt("{s}/toolchains/llvm/prebuilt/{s}/lib64/clang", .{ ndk, host });
    if (firstDirectory(b, clang_root)) |version| {
        const unwind_arch = if (context.target.result.cpu.arch == .aarch64) "aarch64" else "x86_64";
        module.addObjectFile(b.graph.cwdRelativePath(b.fmt("{s}/{s}/lib/linux/{s}/libunwind.a", .{ clang_root, version, unwind_arch })));
    }
    return libc_file;
}

fn configureIosModule(context: Context, module: *std.Build.Module) void {
    const b = context.b;
    const sdk_name = if (context.target.result.abi == .simulator) "iphonesimulator" else "iphoneos";
    const output = b.run(&.{ "xcrun", "--sdk", sdk_name, "--show-sdk-path" });
    const sdk = std.mem.trim(u8, output, &std.ascii.whitespace);
    if (sdk.len == 0) @panic("xcrun returned an empty iOS SDK path");
    module.addFrameworkPath(b.graph.cwdRelativePath(b.fmt("{s}/System/Library/Frameworks", .{sdk})));
    module.addSystemIncludePath(b.graph.cwdRelativePath(b.fmt("{s}/usr/include", .{sdk})));
    module.addLibraryPath(b.graph.cwdRelativePath(b.fmt("{s}/usr/lib", .{sdk})));
}

fn firstDirectory(b: *std.Build, path: []const u8) ?[]const u8 {
    var directory = std.Io.Dir.openDirAbsolute(b.graph.io, path, .{ .iterate = true }) catch return null;
    defer directory.close(b.graph.io);
    var iterator = directory.iterate();
    while (iterator.next(b.graph.io) catch return null) |entry| {
        if (entry.kind == .directory) return b.allocator.dupe(u8, entry.name) catch @panic("out of memory");
    }
    return null;
}

fn normalizeCrateName(b: *std.Build, name: []const u8) []const u8 {
    const result = b.allocator.dupe(u8, name) catch @panic("out of memory");
    for (result) |*byte| if (byte.* == '-') {
        byte.* = '_';
    };
    return result;
}

fn joinComma(b: *std.Build, values: []const []const u8) []const u8 {
    return std.mem.join(b.allocator, ",", values) catch @panic("out of memory");
}

fn cargoTargetVariable(b: *std.Build, triple: []const u8, suffix: []const u8) []const u8 {
    return b.fmt("CARGO_TARGET_{s}_{s}", .{ upperTarget(b, triple), suffix });
}

fn ccTargetVariable(b: *std.Build, triple: []const u8) []const u8 {
    const value = b.allocator.dupe(u8, triple) catch @panic("out of memory");
    for (value) |*byte| if (byte.* == '-' or byte.* == '.') {
        byte.* = '_';
    };
    return b.fmt("CC_{s}", .{value});
}

fn upperTarget(b: *std.Build, triple: []const u8) []const u8 {
    const value = b.allocator.dupe(u8, triple) catch @panic("out of memory");
    for (value) |*byte| {
        byte.* = if (byte.* == '-') '_' else std.ascii.toUpper(byte.*);
    }
    return value;
}
