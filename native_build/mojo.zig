const std = @import("std");

pub const App = struct {
    name: []const u8,
    /// Project folder containing main.mojo.
    src_dir: []const u8,
    rt_shim: ?[]const u8 = null,
    csrc: ?[]const u8 = null,
    /// Registered .mojoc packages this app imports.
    imports: []const []const u8 = &.{},
    /// If supplied, only build the app for these targets.
    targets: ?[]const []const u8 = null,
    /// Native link inputs in linker order.
    link: []const Link = &.{},
    /// Optional host-only Mojo 1.3.0 `--interpreter-libs` compiler plugin(s) for `comptime external_call`.
    interpreter_libs: []const std.Build.LazyPath = &.{},
};

pub const Link = union(enum) {
    static: []const u8,
    shared: []const u8,
    prebuilt: []const PrebuiltLink,
    generated: []const GeneratedLink,
};

pub const GeneratedLink = struct {
    target: []const u8,
    file: std.Build.LazyPath,
};

pub const PrebuiltLink = struct {
    target: []const u8,
    /// Archive, shared library, or Windows import library, relative to the build root.
    file: []const u8,
    /// Files to put beside the executable, using their runtime filenames.
    runtime: []const []const u8 = &.{},
};

pub const Library = struct {
    name: []const u8,
    /// Project folder containing native.mojo and a package named after the folder.
    src_dir: []const u8,
    /// Link shared library via C runtime shim when true; link Mojo runtime libs via zig cc when false.
    use_rt_shim: bool = true,
    /// Optional C ABI consumer source (relative to src_dir) verified against static and shared libraries.
    abi_consumer: ?[]const u8 = null,
    /// Optional C header (relative to src_dir) tracked as an input for abi_consumer.
    abi_header: ?[]const u8 = null,
    /// Registered .mojoc packages this library imports.
    imports: []const []const u8 = &.{},
    /// Native link inputs (e.g. Rust staticlib archives) required by shared library & ABI checks.
    link: []const Link = &.{},
    /// If supplied, only build native libraries for these targets.
    targets: ?[]const []const u8 = null,
    /// Optional host-only Mojo 1.3.0 `--interpreter-libs` compiler plugin(s) for `comptime external_call`.
    interpreter_libs: []const std.Build.LazyPath = &.{},
    /// Optional additional install step run alongside `packages` for this library.
    package_extra_step: ?*std.Build.Step = null,
};

pub const ProjectConfig = struct {
    apps: []const App = &.{},
    libs: []const Library = &.{},
    rt_shim: []const u8 = "csrc/mojo_rt_shim.c",
    dist_dir: []const u8 = "dist",
    targets: []const TargetSpec = &default_targets,
    /// Optional project-wide host-only Mojo 1.3.0 `--interpreter-libs` compiler plugin(s).
    interpreter_libs: []const std.Build.LazyPath = &.{},
};

pub const Runner = union(enum) {
    native,
    rosetta,
    qemu: struct {
        arch: []const u8,
        mode: []const u8,
    },
};

pub const TargetSpec = struct {
    name: []const u8,
    group: []const u8,
    mojo_triple: []const u8,
    zig_triple: []const u8,
    ext: []const u8 = "",
    runner: Runner,
};

pub const default_targets = [_]TargetSpec{
    .{ .name = "macos-arm64", .group = "macos", .mojo_triple = "arm64-apple-macosx", .zig_triple = "aarch64-macos", .runner = .native },
    .{ .name = "macos-x86_64", .group = "macos", .mojo_triple = "x86_64-apple-macosx", .zig_triple = "x86_64-macos", .runner = .rosetta },
    .{ .name = "ios-arm64", .group = "ios", .mojo_triple = "arm64-apple-ios", .zig_triple = "aarch64-maccatalyst", .runner = .native },
    .{ .name = "ios-sim-arm64", .group = "ios", .mojo_triple = "arm64-apple-ios-simulator", .zig_triple = "aarch64-maccatalyst", .runner = .native },
    .{ .name = "ios-sim-x86_64", .group = "ios", .mojo_triple = "x86_64-apple-ios-simulator", .zig_triple = "x86_64-maccatalyst", .runner = .rosetta },
    .{ .name = "linux-aarch64", .group = "linux", .mojo_triple = "aarch64-unknown-linux-gnu", .zig_triple = "aarch64-linux-gnu", .runner = .{ .qemu = .{ .arch = "aarch64", .mode = "linux" } } },
    .{ .name = "linux-x86_64", .group = "linux", .mojo_triple = "x86_64-unknown-linux-gnu", .zig_triple = "x86_64-linux-gnu", .runner = .{ .qemu = .{ .arch = "x86_64", .mode = "linux" } } },
    .{ .name = "android-aarch64", .group = "android", .mojo_triple = "aarch64-unknown-linux-android", .zig_triple = "aarch64-linux-musl", .runner = .{ .qemu = .{ .arch = "aarch64", .mode = "android" } } },
    .{ .name = "android-x86_64", .group = "android", .mojo_triple = "x86_64-unknown-linux-android", .zig_triple = "x86_64-linux-musl", .runner = .{ .qemu = .{ .arch = "x86_64", .mode = "android" } } },
    .{ .name = "windows-aarch64", .group = "windows", .mojo_triple = "aarch64-pc-windows-gnu", .zig_triple = "aarch64-windows-gnu", .ext = ".exe", .runner = .{ .qemu = .{ .arch = "aarch64", .mode = "windows" } } },
    .{ .name = "windows-x86_64", .group = "windows", .mojo_triple = "x86_64-pc-windows-gnu", .zig_triple = "x86_64-windows-gnu", .ext = ".exe", .runner = .{ .qemu = .{ .arch = "x86_64", .mode = "windows" } } },
};

pub const default_mojo_threads: []const u8 = "1";

pub const ConfiguredProject = struct {
    pkgs: []const std.Build.LazyPath,
    pkgs_step: *std.Build.Step,
};

pub fn configure(b: *std.Build, config: ProjectConfig) ConfiguredProject {
    const app_filter = sharedStringOption(b, "app", "App name or 'all' (default: all)") orelse "all";
    const target_filter = sharedStringOption(b, "target-name", "Target name, group (macos/ios/linux/android/windows), or 'all' (default: all)") orelse "all";
    const target_accelerator = sharedStringOption(b, "target-accelerator", "Optional Mojo --target-accelerator value (e.g. 'none')");
    const mojo_threads = resolveMojoThreads(b, default_mojo_threads);

    const lib_filter = sharedStringOption(b, "library", "Library name or 'all'") orelse "all";
    const pkgs_step = b.step("packages", "Precompile portable Mojo packages");
    const libraries_step = b.step("libraries", "Build native static archives");
    const shared_libraries_step = b.step("shared-libraries", "Build native shared libraries");
    const check_static_step = b.step("check-libraries-static", "Compile and link library ABI consumers against static archives");
    const check_shared_step = b.step("check-libraries-shared", "Compile and link library ABI consumers against shared libraries");
    const pkgs = b.allocator.alloc(std.Build.LazyPath, config.libs.len) catch @panic("out of memory");
    const precompile_cmds = b.allocator.alloc(*std.Build.Step.Run, config.libs.len) catch @panic("out of memory");
    var matched_lib = false;

    for (config.libs, pkgs, precompile_cmds) |lib, *pkg, *cmd_slot| {
        const name = lib.name;
        const src_dir = b.path(lib.src_dir);
        const pkg_dir = src_dir.path(b, std.fs.path.basename(lib.src_dir));
        const precompile = b.addSystemCommand(&.{ "mojo", "precompile" });
        precompile.addDirectoryArg(pkg_dir);
        trackMojoSources(b, precompile, pkg_dir);
        precompile.addArg("-o");
        pkg.* = precompile.addOutputFileArg(b.fmt("{s}.mojoc", .{name}));
        cmd_slot.* = precompile;
    }

    for (config.libs, pkgs, precompile_cmds) |lib, pkg, precompile| {
        for (lib.imports) |import| {
            if (libraryIndex(config.libs, import)) |index| {
                addPackageImport(precompile, pkgs[index]);
            } else {
                const fail = b.addFail(b.fmt("Library '{s}' imports unknown Mojo package '{s}'", .{ lib.name, import }));
                precompile.step.dependOn(&fail.step);
            }
        }
        if (!matches(lib_filter, lib.name)) continue;
        matched_lib = true;
        const install_pkg = b.addInstallFile(pkg, b.fmt("mojo/{s}.mojoc", .{lib.name}));
        pkgs_step.dependOn(&install_pkg.step);
        if (lib.package_extra_step) |extra| {
            pkgs_step.dependOn(extra);
        }
    }

    if (!matched_lib) {
        const fail = b.addFail(b.fmt("No library matches '{s}'", .{lib_filter}));
        pkgs_step.dependOn(&fail.step);
        libraries_step.dependOn(&fail.step);
        shared_libraries_step.dependOn(&fail.step);
        check_static_step.dependOn(&fail.step);
        check_shared_step.dependOn(&fail.step);
    }

    const host = b.graph.host;

    // Pure-Zig host QEMU setup & execution tool
    const qemu_tool = b.addExecutable(.{
        .name = "qemu-runner",
        .root_module = b.createModule(.{
            .root_source_file = b.path("native_build/qemu.zig"),
            .target = host,
            .optimize = .ReleaseFast,
        }),
    });

    // Pure-Zig static Linux PID 1 init binaries cross-compiled for QEMU guests
    const guest_init_aarch64 = b.addExecutable(.{
        .name = "guest-init-aarch64",
        .root_module = b.createModule(.{
            .root_source_file = b.path("native_build/guest_init.zig"),
            .target = b.resolveTargetQuery(.{
                .cpu_arch = .aarch64,
                .os_tag = .linux,
                .abi = .musl,
            }),
            .optimize = .ReleaseSmall,
        }),
    });

    const guest_init_x86_64 = b.addExecutable(.{
        .name = "guest-init-x86_64",
        .root_module = b.createModule(.{
            .root_source_file = b.path("native_build/guest_init.zig"),
            .target = b.resolveTargetQuery(.{
                .cpu_arch = .x86_64,
                .os_tag = .linux,
                .abi = .musl,
            }),
            .optimize = .ReleaseSmall,
        }),
    });

    // One-time QEMU guest setup steps
    const setup_aarch64_step = b.step("qemu-setup-aarch64", "Provision pure qemu-system-aarch64 guest image");
    const setup_aarch64_cmd = b.addRunArtifact(qemu_tool);
    setup_aarch64_cmd.addArgs(&.{ "setup", "aarch64" });
    setup_aarch64_cmd.addFileArg(guest_init_aarch64.getEmittedBin());
    setup_aarch64_cmd.has_side_effects = true;
    setup_aarch64_step.dependOn(&setup_aarch64_cmd.step);

    const setup_x86_64_step = b.step("qemu-setup-x86_64", "Provision pure qemu-system-x86_64 guest image");
    const setup_x86_64_cmd = b.addRunArtifact(qemu_tool);
    setup_x86_64_cmd.addArgs(&.{ "setup", "x86_64" });
    setup_x86_64_cmd.addFileArg(guest_init_x86_64.getEmittedBin());
    setup_x86_64_cmd.has_side_effects = true;
    setup_x86_64_step.dependOn(&setup_x86_64_cmd.step);

    // List registered apps, targets, and groups
    const list_step = b.step("list", "List registered apps, targets, and target groups");
    const list_cmd = b.addRunArtifact(qemu_tool);
    list_cmd.has_side_effects = true;
    list_cmd.addArg("list");
    list_cmd.addArg("Apps (defined in build.zig):");
    for (config.apps) |app| list_cmd.addArg(b.fmt("  {s}", .{app.name}));
    list_cmd.addArg("");
    list_cmd.addArg("Libraries (defined in build.zig):");
    for (config.libs) |lib| list_cmd.addArg(b.fmt("  {s}", .{lib.name}));
    list_cmd.addArg("");
    list_cmd.addArg("Targets:");
    for (config.targets) |t| list_cmd.addArg(b.fmt("  {s}", .{t.name}));
    list_cmd.addArg("");
    list_cmd.addArg("Target groups: all, macos, ios, linux, android, windows");
    list_step.dependOn(&list_cmd.step);

    const run_qemu_step = b.step("run-qemu", "Build and run selected app(s) on selected target(s) via pure QEMU / native");

    var matched_any = false;
    var matched_target = false;
    var prev_run: ?*std.Build.Step = null;

    for (config.targets) |spec| {
        if (!matchesTarget(target_filter, spec)) continue;
        matched_target = true;
        const query = std.Target.Query.parse(.{ .arch_os_abi = spec.zig_triple }) catch
            std.debug.panic("Invalid Zig target: {s}", .{spec.zig_triple});
        const target = b.resolveTargetQuery(query);
        const artifacts = b.allocator.alloc(NativeArtifacts, config.libs.len) catch @panic("out of memory");
        @memset(artifacts, .{});
        var runtime_files: RuntimeFiles = .empty;
        defer runtime_files.deinit(b.allocator);

        for (config.libs, artifacts) |lib, *artifact| {
            if (!matches(lib_filter, lib.name)) continue;
            if (lib.targets) |targets| {
                for (targets) |supported| {
                    if (std.mem.eql(u8, supported, spec.name)) break;
                } else continue;
            }
            const archive = artifact.staticArchive(b, spec, target, lib, config.libs, pkgs, config.interpreter_libs, target_accelerator);
            const archive_name = b.fmt("{s}{s}{s}", .{
                target.result.libPrefix(), lib.name, target.result.staticLibSuffix(),
            });
            const install_archive = b.addInstallFile(archive, b.fmt("{s}/{s}", .{ spec.name, archive_name }));
            libraries_step.dependOn(&install_archive.step);

            const shared = artifact.sharedLibrary(b, spec, target.result.os.tag, lib, config.libs, pkgs, config.interpreter_libs, config.rt_shim, target_accelerator);
            const install_shared = b.addInstallFile(shared.runtime, b.fmt("{s}/{s}", .{ spec.name, shared.filename }));
            shared_libraries_step.dependOn(&install_shared.step);

            if (lib.abi_consumer != null) {
                const check_static = artifact.abiConsumerCheck(b, spec, target.result.os.tag, lib, config.interpreter_libs, config.rt_shim, archive, null, "static", target_accelerator);
                check_static_step.dependOn(&check_static.step);
                const runtime_dir: ?std.Build.LazyPath = if (target.result.os.tag == .windows) null else shared.runtime.dirname();
                const check_shared = artifact.abiConsumerCheck(b, spec, target.result.os.tag, lib, config.interpreter_libs, config.rt_shim, shared.link_file, runtime_dir, "shared", target_accelerator);
                check_shared_step.dependOn(&check_shared.step);
            }
        }

        for (config.apps) |app| {
            const name = app.name;
            if (!matches(app_filter, name)) continue;
            if (app.targets) |targets| {
                for (targets) |supported| {
                    if (std.mem.eql(u8, supported, spec.name)) break;
                } else continue;
            }
            matched_any = true;

            // 1. Compile the project's main.mojo to an object file.
            const src_dir = b.path(app.src_dir);
            const mojo_cmd = b.addSystemCommand(&.{ "mojo", "build", "--num-threads", mojo_threads });
            if (target_accelerator) |accel| mojo_cmd.addArgs(&.{ "--target-accelerator", accel });
            addOptionalBuildFlags(b, mojo_cmd);
            addInterpreterLibs(mojo_cmd, config.interpreter_libs);
            addInterpreterLibs(mojo_cmd, app.interpreter_libs);
            mojo_cmd.addFileArg(src_dir.path(b, "main.mojo"));
            trackMojoSources(b, mojo_cmd, src_dir);
            for (app.imports) |import| {
                if (libraryIndex(config.libs, import)) |index| {
                    addPackageImport(mojo_cmd, pkgs[index]);
                } else {
                    const fail = b.addFail(b.fmt("App '{s}' imports unknown Mojo package '{s}'", .{ name, import }));
                    mojo_cmd.step.dependOn(&fail.step);
                }
            }
            mojo_cmd.addArgs(&.{ "--target-triple", spec.mojo_triple, "--emit", "object", "-o" });
            const obj_file = mojo_cmd.addOutputFileArg(b.fmt("{s}_{s}.o", .{ spec.name, name }));

            // 2. Link object + rt_shim with zig cc
            const cc_cmd = b.addSystemCommand(&.{ b.graph.zig_exe, "cc", "-target", spec.zig_triple });
            addOptionalLinkFlags(b, cc_cmd);
            cc_cmd.addFileArg(obj_file);
            cc_cmd.addFileArg(b.path(app.rt_shim orelse config.rt_shim));
            if (app.csrc) |csrc| {
                addCSources(b, cc_cmd, csrc) catch |err| {
                    const fail = b.addFail(b.fmt("Cannot read C sources in '{s}': {s}", .{ csrc, @errorName(err) }));
                    cc_cmd.step.dependOn(&fail.step);
                };
            }
            var runtime_steps: std.ArrayList(*std.Build.Step) = .empty;
            defer runtime_steps.deinit(b.allocator);
            addNativeLinks(b, cc_cmd, config, pkgs, app, spec, target, artifacts, &runtime_files, &runtime_steps, target_accelerator);
            cc_cmd.addArg("-o");
            const bin_file = cc_cmd.addOutputFileArg(b.fmt("{s}_{s}{s}", .{ spec.name, name, spec.ext }));

            // 3. Install into <prefix>/<target>/<app><ext> (prefix = dist via `-p dist`)
            const rel_out = b.fmt("{s}/{s}{s}", .{ spec.name, name, spec.ext });
            const install_bin = b.addInstallFile(bin_file, rel_out);
            for (runtime_steps.items) |step| install_bin.step.dependOn(step);
            b.getInstallStep().dependOn(&install_bin.step);

            // 4. Wire run-qemu step (builds in parallel, runs sequentially for clean output)
            const run_step: *std.Build.Step = switch (spec.runner) {
                .native => blk: {
                    const cmd = b.addSystemCommand(&.{b.fmt("{s}/{s}", .{ config.dist_dir, rel_out })});
                    cmd.has_side_effects = true;
                    break :blk &cmd.step;
                },
                .rosetta => blk: {
                    const cmd = b.addSystemCommand(&.{ "arch", "-x86_64", b.fmt("{s}/{s}", .{ config.dist_dir, rel_out }) });
                    cmd.has_side_effects = true;
                    break :blk &cmd.step;
                },
                .qemu => |q| blk: {
                    const cmd = b.addRunArtifact(qemu_tool);
                    const guest_init_bin = if (std.mem.eql(u8, q.arch, "aarch64"))
                        guest_init_aarch64.getEmittedBin()
                    else
                        guest_init_x86_64.getEmittedBin();
                    cmd.addArgs(&.{ "run", q.arch });
                    cmd.addFileArg(guest_init_bin);
                    cmd.addArgs(&.{ q.mode, spec.name, b.fmt("{s}{s}", .{ name, spec.ext }) });
                    cmd.has_side_effects = true;
                    break :blk &cmd.step;
                },
            };
            run_step.dependOn(&install_bin.step);
            if (prev_run) |prev| run_step.dependOn(prev);
            prev_run = run_step;
            run_qemu_step.dependOn(run_step);
        }
    }

    if (matched_lib and !matched_target) {
        const fail = b.addFail(b.fmt("No target matches '{s}'", .{target_filter}));
        libraries_step.dependOn(&fail.step);
        shared_libraries_step.dependOn(&fail.step);
        check_static_step.dependOn(&fail.step);
        check_shared_step.dependOn(&fail.step);
    }

    if (!matched_any and (config.apps.len > 0 or !std.mem.eql(u8, app_filter, "all"))) {
        const fail = b.addFail(b.fmt(
            "No matching (app='{s}', target-name='{s}'). Run 'pixi run list' to see valid values.",
            .{ app_filter, target_filter },
        ));
        b.getInstallStep().dependOn(&fail.step);
        run_qemu_step.dependOn(&fail.step);
    }
    return .{ .pkgs = pkgs, .pkgs_step = pkgs_step };
}

const NativeArtifacts = struct {
    object: ?std.Build.LazyPath = null,
    archive: ?std.Build.LazyPath = null,
    shared: ?SharedArtifact = null,

    fn nativeObject(
        self: *NativeArtifacts,
        b: *std.Build,
        spec: TargetSpec,
        lib: Library,
        all_libs: []const Library,
        pkgs: []const std.Build.LazyPath,
        project_interpreter_libs: []const std.Build.LazyPath,
        target_accelerator: ?[]const u8,
    ) std.Build.LazyPath {
        if (self.object) |object| return object;
        const src_dir = b.path(lib.src_dir);
        const pkg_dir = src_dir.path(b, std.fs.path.basename(lib.src_dir));
        const mojo_threads = resolveMojoThreads(b, default_mojo_threads);
        const compile = b.addSystemCommand(&.{ "mojo", "build", "--num-threads", mojo_threads });
        if (target_accelerator) |accel| compile.addArgs(&.{ "--target-accelerator", accel });
        addOptionalBuildFlags(b, compile);
        addInterpreterLibs(compile, project_interpreter_libs);
        addInterpreterLibs(compile, lib.interpreter_libs);
        compile.addFileArg(src_dir.path(b, "native.mojo"));
        compile.addArg("-I");
        compile.addDirectoryArg(src_dir);
        for (lib.imports) |import| {
            if (libraryIndex(all_libs, import)) |index| {
                addPackageImport(compile, pkgs[index]);
            } else {
                const fail = b.addFail(b.fmt("Library '{s}' imports unknown Mojo package '{s}'", .{ lib.name, import }));
                compile.step.dependOn(&fail.step);
            }
        }
        trackMojoSources(b, compile, pkg_dir);
        compile.addArgs(&.{ "--target-triple", spec.mojo_triple, "--emit", "object", "-o" });
        const object = compile.addOutputFileArg(b.fmt("{s}.o", .{lib.name}));
        self.object = object;
        return object;
    }

    fn staticArchive(
        self: *NativeArtifacts,
        b: *std.Build,
        spec: TargetSpec,
        target: std.Build.ResolvedTarget,
        lib: Library,
        all_libs: []const Library,
        pkgs: []const std.Build.LazyPath,
        project_interpreter_libs: []const std.Build.LazyPath,
        target_accelerator: ?[]const u8,
    ) std.Build.LazyPath {
        if (self.archive) |archive| return archive;
        const module = b.createModule(.{ .target = target });
        module.addObjectFile(self.nativeObject(b, spec, lib, all_libs, pkgs, project_interpreter_libs, target_accelerator));
        const archive = b.addLibrary(.{
            .name = lib.name,
            .linkage = .static,
            .root_module = module,
        }).getEmittedBin();
        self.archive = archive;
        return archive;
    }

    fn sharedLibrary(
        self: *NativeArtifacts,
        b: *std.Build,
        spec: TargetSpec,
        os: std.Target.Os.Tag,
        lib: Library,
        all_libs: []const Library,
        pkgs: []const std.Build.LazyPath,
        project_interpreter_libs: []const std.Build.LazyPath,
        rt_shim: []const u8,
        target_accelerator: ?[]const u8,
    ) SharedArtifact {
        if (self.shared) |shared| return shared;
        const filename = if (os == .windows)
            b.fmt("{s}.dll", .{lib.name})
        else
            b.fmt("lib{s}.{s}", .{ lib.name, if (os.isDarwin()) "dylib" else "so" });
        const cc = b.addSystemCommand(&.{ b.graph.zig_exe, "cc", "-target", spec.zig_triple, "-shared" });
        addOptionalLinkFlags(b, cc);
        cc.addFileArg(self.nativeObject(b, spec, lib, all_libs, pkgs, project_interpreter_libs, target_accelerator));
        addLibraryNativeLinks(b, cc, lib, spec, os);
        if (lib.use_rt_shim) {
            // The executable supplies its own shim. Keep the shared library's copy private.
            cc.addArg("-fvisibility=hidden");
            cc.addFileArg(b.path(rt_shim));
        } else {
            addMojoRuntimeLinkFlags(b, cc, os);
        }

        const import_file = if (os == .windows)
            cc.addPrefixedOutputFileArg("-Wl,--out-implib,", b.fmt("lib{s}.dll.a", .{lib.name}))
        else
            null;
        if (os.isDarwin()) {
            cc.addArg(b.fmt("-Wl,-install_name,@rpath/{s}", .{filename}));
        } else if (os != .windows) {
            cc.addArg(b.fmt("-Wl,-soname,{s}", .{filename}));
        }
        cc.addArg("-o");
        const runtime = cc.addOutputFileArg(filename);
        const shared: SharedArtifact = .{ .link_file = import_file orelse runtime, .runtime = runtime, .filename = filename };
        self.shared = shared;
        return shared;
    }

    fn abiConsumerCheck(
        self: *NativeArtifacts,
        b: *std.Build,
        spec: TargetSpec,
        os: std.Target.Os.Tag,
        lib: Library,
        project_interpreter_libs: []const std.Build.LazyPath,
        rt_shim: []const u8,
        artifact: std.Build.LazyPath,
        runtime_dir: ?std.Build.LazyPath,
        kind: []const u8,
        target_accelerator: ?[]const u8,
    ) *std.Build.Step.Run {
        _ = self;
        const src_dir = b.path(lib.src_dir);
        const consumer_src = src_dir.path(b, lib.abi_consumer.?);
        const mojo_threads = resolveMojoThreads(b, default_mojo_threads);
        const compile = b.addSystemCommand(&.{ "mojo", "build", "--num-threads", mojo_threads, "-O1" });
        if (target_accelerator) |accel| compile.addArgs(&.{ "--target-accelerator", accel });
        addOptionalBuildFlags(b, compile);
        addInterpreterLibs(compile, project_interpreter_libs);
        addInterpreterLibs(compile, lib.interpreter_libs);
        compile.addFileArg(consumer_src);
        if (lib.abi_header) |header| compile.addFileInput(src_dir.path(b, header));
        compile.addArgs(&.{ "--target-triple", spec.mojo_triple, "--emit", "object", "-o" });
        const obj = compile.addOutputFileArg(b.fmt("{s}-{s}-consumer-{s}.o", .{ spec.name, lib.name, kind }));

        const cc = b.addSystemCommand(&.{ b.graph.zig_exe, "cc", "-target", spec.zig_triple });
        addOptionalLinkFlags(b, cc);
        cc.addFileArg(obj);
        cc.addFileArg(artifact);
        if (std.mem.eql(u8, kind, "static")) {
            addLibraryNativeLinks(b, cc, lib, spec, os);
        }
        if (lib.use_rt_shim) {
            cc.addFileArg(b.path(rt_shim));
        } else {
            addMojoRuntimeLinkFlags(b, cc, os);
        }
        if (runtime_dir) |directory| {
            if (os.isDarwin()) {
                cc.addPrefixedDirectoryArg("-Wl,-rpath,", directory);
            } else if (os == .linux) {
                cc.addArg("-Wl,--disable-new-dtags");
                cc.addPrefixedDirectoryArg("-Wl,-rpath,", directory);
            }
        }
        cc.addArg("-o");
        _ = cc.addOutputFileArg(b.fmt("{s}-{s}-consumer-{s}{s}", .{ spec.name, lib.name, kind, spec.ext }));
        return cc;
    }
};

fn addLibraryNativeLinks(
    b: *std.Build,
    cc: *std.Build.Step.Run,
    lib: Library,
    spec: TargetSpec,
    os: std.Target.Os.Tag,
) void {
    var added_native = false;
    for (lib.link) |link| switch (link) {
        .prebuilt => |files| {
            for (files) |file| {
                if (!std.mem.eql(u8, file.target, spec.name)) continue;
                cc.addFileArg(b.path(file.file));
                added_native = true;
                break;
            }
        },
        .generated => |files| {
            for (files) |file| {
                if (!std.mem.eql(u8, file.target, spec.name)) continue;
                cc.addFileArg(file.file);
                added_native = true;
                break;
            }
        },
        .static, .shared => {},
    };
    if (added_native) {
        switch (os) {
            .macos => cc.addArgs(&.{ "-lc", "-liconv" }),
            .linux => cc.addArgs(&.{ "-lc", "-lm", "-lpthread", "-ldl", "-lunwind" }),
            .windows => cc.addArgs(&.{ "-lkernel32", "-lws2_32", "-luserenv", "-lntdll", "-lbcrypt", "-lunwind", "-lc" }),
            else => cc.addArg("-lc"),
        }
    }
}

fn addMojoRuntimeLinkFlags(b: *std.Build, cc: *std.Build.Step.Run, os: std.Target.Os.Tag) void {
    const prefix = b.graph.environ_map.get("CONDA_PREFIX") orelse {
        const fail = b.addFail("Linking a non-shim Mojo library requires an active CONDA_PREFIX");
        cc.step.dependOn(&fail.step);
        return;
    };
    const lib_dir = b.pathJoin(&.{ prefix, "lib" });
    cc.addArgs(&.{ b.fmt("-L{s}", .{lib_dir}), "-lKGENCompilerRTShared", "-lAsyncRTMojoBindings" });
    if (os.isDarwin()) {
        cc.addArg(b.fmt("-Wl,-rpath,{s}", .{lib_dir}));
    } else if (os == .linux) {
        cc.addArgs(&.{ "-Wl,--disable-new-dtags", b.fmt("-Wl,-rpath,{s}", .{lib_dir}) });
    }
}

const SharedArtifact = struct {
    link_file: std.Build.LazyPath,
    runtime: std.Build.LazyPath,
    filename: []const u8,
};

const RuntimeFiles = std.StringHashMapUnmanaged(struct {
    source: std.Build.LazyPath,
    step: *std.Build.Step,
});

fn addNativeLinks(
    b: *std.Build,
    cc: *std.Build.Step.Run,
    config: ProjectConfig,
    pkgs: []const std.Build.LazyPath,
    app: App,
    spec: TargetSpec,
    target: std.Build.ResolvedTarget,
    artifacts: []NativeArtifacts,
    runtime_files: *RuntimeFiles,
    runtime_steps: *std.ArrayList(*std.Build.Step),
    target_accelerator: ?[]const u8,
) void {
    const os = target.result.os.tag;
    for (app.link) |link| switch (link) {
        .static, .shared => |name| {
            const index = libraryIndex(config.libs, name) orelse {
                const fail = b.addFail(b.fmt("App '{s}' links unknown native library '{s}'", .{ app.name, name }));
                cc.step.dependOn(&fail.step);
                continue;
            };
            const artifact = &artifacts[index];
            const lib = config.libs[index];
            if (link == .static) {
                cc.addFileArg(artifact.staticArchive(b, spec, target, lib, config.libs, pkgs, config.interpreter_libs, target_accelerator));
            } else {
                const shared = artifact.sharedLibrary(b, spec, os, lib, config.libs, pkgs, config.interpreter_libs, config.rt_shim, target_accelerator);
                cc.addFileArg(shared.link_file);
                stageRuntimeFile(b, runtime_files, runtime_steps, spec, shared.runtime, shared.filename);
            }
        },
        .prebuilt => |files| {
            for (files) |file| {
                if (!std.mem.eql(u8, file.target, spec.name)) continue;
                cc.addFileArg(b.path(file.file));
                for (file.runtime) |path| {
                    stageRuntimeFile(b, runtime_files, runtime_steps, spec, b.path(path), std.fs.path.basename(path));
                }
                break;
            } else {
                const fail = b.addFail(b.fmt("App '{s}' is missing a prebuilt link input for '{s}'", .{ app.name, spec.name }));
                cc.step.dependOn(&fail.step);
            }
        },
        .generated => |files| {
            for (files) |file| {
                if (!std.mem.eql(u8, file.target, spec.name)) continue;
                cc.addFileArg(file.file);
                break;
            } else {
                const fail = b.addFail(b.fmt("App '{s}' is missing a generated link input for '{s}'", .{ app.name, spec.name }));
                cc.step.dependOn(&fail.step);
            }
        },
    };
    if (runtime_steps.items.len != 0) {
        if (os.isDarwin()) {
            cc.addArg("-Wl,-rpath,@loader_path");
        } else if (os == .linux) {
            cc.addArgs(&.{ "-Wl,--disable-new-dtags", "-Wl,-rpath,$ORIGIN" });
        }
    }
}

fn stageRuntimeFile(
    b: *std.Build,
    files: *RuntimeFiles,
    steps: *std.ArrayList(*std.Build.Step),
    spec: TargetSpec,
    source: std.Build.LazyPath,
    filename: []const u8,
) void {
    const result = files.getOrPut(b.allocator, filename) catch @panic("out of memory");
    if (!result.found_existing) {
        const install = b.addInstallFile(source, b.fmt("{s}/{s}", .{ spec.name, filename }));
        result.value_ptr.* = .{ .source = source, .step = &install.step };
    } else if (!std.meta.eql(result.value_ptr.source, source)) {
        const fail = b.addFail(b.fmt("Conflicting runtime files named '{s}' for '{s}'", .{ filename, spec.name }));
        steps.append(b.allocator, &fail.step) catch @panic("out of memory");
        return;
    }
    steps.append(b.allocator, result.value_ptr.step) catch @panic("out of memory");
}

fn libraryIndex(libs: []const Library, name: []const u8) ?usize {
    for (libs, 0..) |lib, index| {
        if (std.mem.eql(u8, lib.name, name)) return index;
    }
    return null;
}

fn trackMojoSources(b: *std.Build, command: *std.Build.Step.Run, source: std.Build.LazyPath) void {
    // Zig's directory arguments do not track the contents for caching.
    trackMojoSourcesInDir(b, command, source) catch |err| {
        // Let the compiler report a missing entry point or package directory.
        if (err == error.FileNotFound) return;
        const fail = b.addFail(b.fmt("Cannot read Mojo sources in '{s}': {s}", .{ source.getDisplayName(), @errorName(err) }));
        command.step.dependOn(&fail.step);
    };
}

fn trackMojoSourcesInDir(b: *std.Build, command: *std.Build.Step.Run, source: std.Build.LazyPath) !void {
    const io = b.graph.io;
    const dir = try openSourceDir(b, source);
    defer dir.close(io);
    var walker = try dir.walk(b.allocator);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind == .file and std.mem.endsWith(u8, entry.basename, ".mojo")) {
            command.addFileInput(source.path(b, entry.path));
        } else if (entry.kind == .directory) {
            b.dependOnDirectoryContents(source.path(b, entry.path));
        }
    }
}

fn addCSources(b: *std.Build, command: *std.Build.Step.Run, csrc: []const u8) !void {
    const io = b.graph.io;
    const source = b.path(csrc);
    const dir = try openSourceDir(b, source);
    defer dir.close(io);

    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(b.allocator);
    var iterator = dir.iterate();
    while (try iterator.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (std.mem.endsWith(u8, entry.name, ".c")) {
            try names.append(b.allocator, b.dupe(entry.name));
        } else if (std.mem.endsWith(u8, entry.name, ".h")) {
            command.addFileInput(source.path(b, entry.name));
        }
    }

    std.mem.sort([]const u8, names.items, {}, struct {
        fn lessThan(_: void, lhs: []const u8, rhs: []const u8) bool {
            return std.mem.lessThan(u8, lhs, rhs);
        }
    }.lessThan);
    for (names.items) |name| command.addFileArg(source.path(b, name));
}

fn openSourceDir(b: *std.Build, source: std.Build.LazyPath) !std.Io.Dir {
    const dir = b.root.openDir(b.graph.io, source.src_path.sub_path, .{ .iterate = true }) catch |err| {
        // A missing project directory may be created after this invocation.
        b.graph.poisonCache();
        return err;
    };
    b.dependOnDirectoryContents(source);
    return dir;
}

pub fn addPackageImport(command: *std.Build.Step.Run, pkg: std.Build.LazyPath) void {
    command.addArg("-I");
    command.addDirectoryArg(pkg.dirname());
    command.addFileInput(pkg);
}

pub fn sharedStringOption(b: *std.Build, name: []const u8, description: []const u8) ?[]const u8 {
    if (!b.available_options_map.contains(name)) {
        return b.option([]const u8, name, description);
    }
    const provided = b.user_input_options.get(name) orelse return null;
    return switch (provided) {
        .scalar => |value| value,
        else => null,
    };
}

pub fn sharedBoolOption(b: *std.Build, name: []const u8, description: []const u8) bool {
    if (!b.available_options_map.contains(name)) {
        return b.option(bool, name, description) orelse false;
    }
    const provided = b.user_input_options.get(name) orelse return false;
    return switch (provided) {
        .scalar => |value| std.mem.eql(u8, value, "true"),
        .flag => true,
        else => false,
    };
}

/// Pass Mojo 1.3.0 `--interpreter-libs <lib>` compiler plugin path(s) and track them as build inputs.
pub fn addInterpreterLibs(command: *std.Build.Step.Run, libs: []const std.Build.LazyPath) void {
    for (libs) |lib| {
        command.addArg("--interpreter-libs");
        command.addFileArg(lib);
        command.addFileInput(lib);
    }
}

/// Append opt-in Mojo 1.3.0 build instrumentation flags:
/// - `-Dmojo-profile=true` -> `--elaboration-stats --parser-stats`
/// - `-Dsanitize-thread=true` -> `--sanitize thread`
pub fn addOptionalBuildFlags(b: *std.Build, command: *std.Build.Step.Run) void {
    if (sharedBoolOption(b, "mojo-profile", "Pass --elaboration-stats and --parser-stats to mojo build")) {
        command.addArgs(&.{ "--elaboration-stats", "--parser-stats" });
    }
    if (sharedBoolOption(b, "sanitize-thread", "Pass --sanitize thread to mojo build (ThreadSanitizer)")) {
        command.addArgs(&.{ "--sanitize", "thread" });
    }
}

/// Append `-fsanitize=thread` to `zig cc` linking when `-Dsanitize-thread=true` is enabled.
pub fn addOptionalLinkFlags(b: *std.Build, cc: *std.Build.Step.Run) void {
    if (sharedBoolOption(b, "sanitize-thread", "Pass --sanitize thread to mojo build (ThreadSanitizer)")) {
        cc.addArg("-fsanitize=thread");
    }
}

pub const TrackDirOptions = struct {
    ignore_dirs: []const []const u8 = &.{
        ".zig-cache",
        "zig-out",
        ".pixi",
        ".git",
        "node_modules",
        "target",
    },
    track_root_dir: bool = true,
};

/// Recursively track all `.mojo` files under `sub_path` using make-time `addFileInput`
/// and directory-entry tracking (`b.dependOnDirectoryContents` — NEVER configure-time
/// `b.dependOnFileContents` on source files!).
pub fn trackMojoDir(
    b: *std.Build,
    cmd: *std.Build.Step.Run,
    sub_path: []const u8,
    options: TrackDirOptions,
) void {
    const io = b.graph.io;
    const is_root = std.mem.eql(u8, sub_path, ".");
    var dir = b.root.openDir(io, sub_path, .{ .iterate = true }) catch |err| {
        const fail = b.addFail(b.fmt("Cannot open Mojo source directory '{s}': {s}", .{ sub_path, @errorName(err) }));
        cmd.step.dependOn(&fail.step);
        return;
    };
    defer dir.close(io);
    // Note: Zig 0.17's Cache.resolveAppendPath normalizes `b.path(".")` to an empty
    // sub_path `""` relative to `build_root` when invoked via `--build-file <subdir>/build.zig`,
    // causing `openat(dirfd, "") -> ENOENT -> FileSystemFailure` on macOS. Every nested
    // non-ignored subdirectory still registers `b.dependOnDirectoryContents`.
    if (!is_root) {
        b.dependOnDirectoryContents(b.path(sub_path));
    }

    var it = dir.iterate();
    while (it.next(io) catch |err| {
        const fail = b.addFail(b.fmt("Cannot enumerate Mojo source directory '{s}': {s}", .{ sub_path, @errorName(err) }));
        cmd.step.dependOn(&fail.step);
        return;
    }) |entry| {
        if (entry.kind == .directory) {
            var ignored = false;
            for (options.ignore_dirs) |skip| {
                if (std.mem.eql(u8, entry.name, skip)) {
                    ignored = true;
                    break;
                }
            }
            if (ignored) continue;
            const child = if (is_root) b.dupe(entry.name) else b.pathJoin(&.{ sub_path, entry.name });
            trackMojoDir(b, cmd, child, .{
                .ignore_dirs = options.ignore_dirs,
                .track_root_dir = true,
            });
        } else if (entry.kind == .file and std.mem.endsWith(u8, entry.name, ".mojo")) {
            const rel = if (is_root) b.dupe(entry.name) else b.pathJoin(&.{ sub_path, entry.name });
            cmd.addFileInput(b.path(rel));
        }
    }
}

/// Add a 100%-cached compile-fail Mojo negative test emitting a `.neg.ok` stamp file
/// (no `/tmp/*-$$.o` collisions under parallel `-jN` runs and zero re-execution on cache hit).
pub fn addNegativeCompileTest(
    b: *std.Build,
    mojo_exe: []const u8,
    src_path: []const u8,
    include_dir_paths: []const []const u8,
    include_lazy_dirs: []const std.Build.LazyPath,
    input_files: []const std.Build.LazyPath,
) *std.Build.Step.Run {
    const stem = std.fs.path.stem(src_path);
    const mojo_threads = resolveMojoThreads(b, default_mojo_threads);
    const neg = b.addSystemCommand(&.{
        "sh",
        "-c",
        "mojo_bin=\"$1\"; threads=\"$2\"; src=\"$3\"; stamp=\"$4\"; shift 4; " ++
            "tmp_obj=\"${stamp}.tmp.o\"; " ++
            "\"$mojo_bin\" build --target-accelerator none --num-threads \"$threads\" -O0 --emit object \"$@\" \"$src\" -o \"$tmp_obj\" >/dev/null 2>&1; " ++
            "rc=$?; rm -f \"$tmp_obj\"; " ++
            "if [ $rc -eq 1 ]; then printf 'ok\\n' > \"$stamp\"; exit 0; fi; " ++
            "rm -f \"$stamp\"; echo \"NEGATIVE TEST EXPECTED EXIT 1 BUT GOT $rc: $src\"; exit 1",
        "_",
        mojo_exe,
        mojo_threads,
    });
    neg.setCwd(b.path("."));
    neg.addFileArg(b.path(src_path));
    _ = neg.addOutputFileArg(b.fmt("{s}.neg.ok", .{stem}));
    for (include_lazy_dirs) |inc| {
        neg.addArg("-I");
        neg.addDirectoryArg(inc);
    }
    for (include_dir_paths) |inc| {
        neg.addArgs(&.{ "-I", inc });
    }
    for (input_files) |inp| {
        neg.addFileInput(inp);
    }
    return neg;
}

/// Resolve configurable `--num-threads` value for `mojo build` (`-Dmojo-threads=<N>`).
pub fn resolveMojoThreads(b: *std.Build, default_threads: []const u8) []const u8 {
    return sharedStringOption(b, "mojo-threads", "Number of threads passed to mojo build --num-threads") orelse default_threads;
}

/// Append Mojo runtime and platform system link flags using `-Dmojo-lib-dir` or `CONDA_PREFIX/lib`.
pub fn addMojoRuntimeLinkFlagsEx(
    b: *std.Build,
    cc: *std.Build.Step.Run,
    os: std.Target.Os.Tag,
    darwin_frameworks: []const []const u8,
) void {
    const lib_dir = sharedStringOption(b, "mojo-lib-dir", "Directory containing Mojo runtime shared libraries") orelse blk: {
        const prefix = b.graph.environ_map.get("CONDA_PREFIX") orelse {
            const fail = b.addFail("Linking Mojo binaries requires -Dmojo-lib-dir or an active CONDA_PREFIX");
            cc.step.dependOn(&fail.step);
            return;
        };
        break :blk b.pathJoin(&.{ prefix, "lib" });
    };
    cc.addArgs(&.{ b.fmt("-L{s}", .{lib_dir}), "-lKGENCompilerRTShared", "-lAsyncRTMojoBindings" });
    if (os.isDarwin()) {
        cc.addArgs(&.{ b.fmt("-Wl,-rpath,{s}", .{lib_dir}), "-lc", "-liconv" });
        for (darwin_frameworks) |fw| {
            cc.addArgs(&.{ "-framework", fw });
        }
    } else if (os == .linux) {
        cc.addArgs(&.{ "-Wl,--disable-new-dtags", b.fmt("-Wl,-rpath,{s}", .{lib_dir}), "-lc", "-lm", "-lpthread", "-ldl", "-lunwind" });
    }
}

pub fn matches(filter: []const u8, name: []const u8) bool {
    return std.mem.eql(u8, filter, "all") or std.mem.eql(u8, filter, name);
}

pub fn matchesTarget(filter: []const u8, spec: TargetSpec) bool {
    return matches(filter, spec.name) or std.mem.eql(u8, filter, spec.group);
}
