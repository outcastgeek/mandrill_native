//! Pure-Mojo `effect_html` local Zig build: package precompilation, positive compile checks,
//! compile-fail negative verification, and runnable unit/live-ASGI test binaries.
const std = @import("std");

pub fn build(b: *std.Build) void {
    const optimize = b.standardOptimizeOption(.{});
    const mojo = b.option([]const u8, "mojo", "Mojo compiler executable") orelse "mojo";
    const asgi_archive = b.option(
        []const u8,
        "asgi-archive",
        "Path to libasgi_server.a for linking ASGI-integrated runtime tests",
    );
    const os = b.graph.host.result.os.tag;
    const mojo_opt = if (optimize == .debug) "-O0" else "-O3";
    const dist_mojo_dir = absolutePath(b, "../../dist/mojo");

    // -----------------------------------------------------------------------
    // 1. Precompile portable `effect_html.mojoc` against dist/mojo/{effect,asgi}.mojoc
    // -----------------------------------------------------------------------
    const pkg_step = b.step("package", "Precompile portable zig-out/mojo/effect_html.mojoc");
    const precompile = b.addSystemCommand(&.{
        mojo,
        "precompile",
        "-I",
        dist_mojo_dir,
    });
    precompile.setCwd(b.path("."));
    precompile.addDirectoryArg(b.path("effect_html"));
    trackMojoDir(b, precompile, "effect_html") catch |err| @panic(@errorName(err));
    precompile.addFileInput(b.graph.cwdRelativePath(absolutePath(b, "../../dist/mojo/effect.mojoc")));
    precompile.addFileInput(b.graph.cwdRelativePath(absolutePath(b, "../../dist/mojo/asgi.mojoc")));
    precompile.addArg("-o");
    const pkg_file = precompile.addOutputFileArg("effect_html.mojoc");
    const install_pkg = b.addInstallFile(pkg_file, "mojo/effect_html.mojoc");
    pkg_step.dependOn(&install_pkg.step);

    // Stage effect_html.mojoc in a dedicated generated include directory for downstream tests.
    const pkg_dir_wf = b.addWriteFiles();
    _ = pkg_dir_wf.addCopyFile(pkg_file, "effect_html.mojoc");
    const pkg_inc_dir = pkg_dir_wf.getDirectory();

    // -----------------------------------------------------------------------
    // 2. Positive sources, compile-fail negatives & runnable unit test binaries
    // -----------------------------------------------------------------------
    addChecks(
        b,
        mojo,
        mojo_opt,
        os,
        dist_mojo_dir,
        pkg_file,
        pkg_inc_dir,
        &precompile.step,
        asgi_archive,
    ) catch |err| @panic(@errorName(err));
}

fn addChecks(
    b: *std.Build,
    mojo: []const u8,
    mojo_opt: []const u8,
    os: std.Target.Os.Tag,
    dist_mojo_dir: []const u8,
    pkg_file: std.Build.LazyPath,
    pkg_inc_dir: std.Build.LazyPath,
    precompile_step: *std.Build.Step,
    asgi_archive_opt: ?[]const u8,
) !void {
    const sources = b.step("check-sources", "Compile positive effect_html test sources to cached objects");
    const negatives = b.step("check-negative", "Verify compile-fail negative tests are rejected by Mojo 1.3");
    const unit_bins = b.step("build-unit-tests", "Build runnable Mojo effect_html unit & live ASGI test binaries");
    const core_bins = b.step("build-core-tests", "Build 100% pure-Mojo core effect_html unit test binaries (0 Rust archives)");

    const directory = b.root.openDir(b.graph.io, "tests", .{ .iterate = true }) catch return;
    defer directory.close(b.graph.io);
    b.dependOnDirectoryContents(b.path("tests"));

    var walker = try directory.walk(b.allocator);
    defer walker.deinit();
    while (try walker.next(b.graph.io)) |entry| {
        if (entry.kind == .directory) {
            b.dependOnDirectoryContents(b.path(b.fmt("tests/{s}", .{entry.path})));
            continue;
        }
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, ".mojo")) continue;
        const path = b.fmt("tests/{s}", .{entry.path});
        b.dependOnFileContents(b.path(path));

        if (std.mem.indexOf(u8, path, "/negative/") != null) {
            const neg = b.addSystemCommand(&.{
                "sh",
                "-c",
                "mojo_bin=\"$1\"; dist_inc=\"$2\"; pkg_inc=\"$3\"; src=\"$4\"; " ++
                    "\"$mojo_bin\" build --target-accelerator none --num-threads 1 -O0 --emit object " ++
                    "-I \"$dist_inc\" -I \"$pkg_inc\" \"$src\" -o /tmp/effect-html-neg-$$.o >/dev/null 2>&1; " ++
                    "rc=$?; rm -f /tmp/effect-html-neg-$$.o; " ++
                    "if [ $rc -eq 1 ]; then exit 0; fi; " ++
                    "echo \"NEGATIVE TEST EXPECTED EXIT 1 BUT GOT $rc: $src\"; exit 1",
                "_",
                mojo,
                dist_mojo_dir,
            });
            neg.addDirectoryArg(pkg_inc_dir);
            neg.addArg(path);
            neg.setCwd(b.path("."));
            neg.step.dependOn(precompile_step);
            neg.addFileInput(b.path(path));
            neg.addFileInput(pkg_file);
            neg.addFileInput(b.graph.cwdRelativePath(absolutePath(b, "../../dist/mojo/effect.mojoc")));
            neg.addFileInput(b.graph.cwdRelativePath(absolutePath(b, "../../dist/mojo/asgi.mojoc")));
            negatives.dependOn(&neg.step);
            continue;
        }

        const command = b.addSystemCommand(&.{
            mojo,
            "build",
            "--target-accelerator",
            "none",
            "--num-threads",
            "1",
            mojo_opt,
            "--emit",
            "object",
            "-I",
            dist_mojo_dir,
            "-I",
        });
        command.addDirectoryArg(pkg_inc_dir);
        command.setCwd(b.path("."));
        command.step.dependOn(precompile_step);
        command.addFileInput(pkg_file);
        command.addFileInput(b.graph.cwdRelativePath(absolutePath(b, "../../dist/mojo/effect.mojoc")));
        command.addFileInput(b.graph.cwdRelativePath(absolutePath(b, "../../dist/mojo/asgi.mojoc")));
        command.addFileArg(b.path(path));
        command.addArg("-o");
        const stem = std.fs.path.stem(path);
        const obj = command.addOutputFileArg(b.fmt("{s}.o", .{stem}));
        sources.dependOn(&command.step);

        if (std.mem.startsWith(u8, path, "tests/unit/test_")) {
            const is_pure_core = std.mem.eql(u8, stem, "test_effect_html_core");
            const cc = b.addSystemCommand(&.{ b.graph.zig_exe, "cc" });
            cc.setCwd(b.path("."));
            cc.addFileArg(obj);
            if (!is_pure_core) {
                if (asgi_archive_opt) |archive| {
                    cc.addArg(archive);
                } else {
                    const default_archive = resolveDefaultAsgiArchive(b, os);
                    if (default_archive) |archive| {
                        cc.addArg(archive);
                    }
                }
            }
            addMojoAndSystemLinkFlags(b, cc, os);
            cc.addArg("-o");
            const bin = cc.addOutputFileArg(stem);
            const install = b.addInstallBinFile(bin, stem);
            if (is_pure_core) {
                core_bins.dependOn(&install.step);
            }
            unit_bins.dependOn(&install.step);
        }
    }
}

fn resolveDefaultAsgiArchive(b: *std.Build, os: std.Target.Os.Tag) ?[]const u8 {
    const candidates: []const []const u8 = if (os.isDarwin()) &.{
        "../../dist/macos-arm64/libasgi_server.a",
        "../../mpkgs/asgi/zig-out/native/libasgi_server.a",
        "../../mpkgs/asgi/rust/target/release/libasgi_server.a",
        "../../mpkgs/asgi/rust/target/debug/libasgi_server.a",
    } else &.{
        "../../dist/linux-x86_64/libasgi_server.a",
        "../../dist/linux-aarch64/libasgi_server.a",
        "../../mpkgs/asgi/zig-out/native/libasgi_server.a",
        "../../mpkgs/asgi/rust/target/release/libasgi_server.a",
        "../../mpkgs/asgi/rust/target/debug/libasgi_server.a",
    };
    for (candidates) |rel| {
        const abs = absolutePath(b, rel);
        if (std.Io.Dir.accessAbsolute(b.graph.io, abs, .{})) |_| {
            return abs;
        } else |_| {}
    }
    return null;
}

fn trackMojoDir(b: *std.Build, cmd: *std.Build.Step.Run, rel_dir: []const u8) !void {
    const dir = try b.root.openDir(b.graph.io, rel_dir, .{ .iterate = true });
    defer dir.close(b.graph.io);
    b.dependOnDirectoryContents(b.path(rel_dir));
    var walker = try dir.walk(b.allocator);
    defer walker.deinit();
    while (try walker.next(b.graph.io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, ".mojo")) continue;
        const p = b.fmt("{s}/{s}", .{ rel_dir, entry.path });
        b.dependOnFileContents(b.path(p));
        cmd.addFileInput(b.path(p));
    }
}

fn addMojoAndSystemLinkFlags(b: *std.Build, cc: *std.Build.Step.Run, os: std.Target.Os.Tag) void {
    const prefix = b.graph.environ_map.get("CONDA_PREFIX") orelse {
        const fail = b.addFail("Linking Mojo binaries requires an active CONDA_PREFIX");
        cc.step.dependOn(&fail.step);
        return;
    };
    const lib_dir = b.pathJoin(&.{ prefix, "lib" });
    cc.addArgs(&.{ b.fmt("-L{s}", .{lib_dir}), "-lKGENCompilerRTShared", "-lAsyncRTMojoBindings" });
    if (os.isDarwin()) {
        cc.addArgs(&.{ b.fmt("-Wl,-rpath,{s}", .{lib_dir}), "-lc", "-liconv" });
    } else if (os == .linux) {
        cc.addArgs(&.{ "-Wl,--disable-new-dtags", b.fmt("-Wl,-rpath,{s}", .{lib_dir}), "-lc", "-lm", "-lpthread", "-ldl", "-lunwind" });
    }
}

fn absolutePath(b: *std.Build, path: []const u8) []const u8 {
    const root = std.Io.Dir.cwd().realPathFileAlloc(
        b.graph.io,
        b.root.joinString(b.allocator, "") catch @panic("OOM"),
        b.allocator,
    ) catch @panic("cannot resolve effect_html build root");
    return b.pathResolve(&.{ root, path });
}
