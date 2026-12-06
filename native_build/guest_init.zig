const std = @import("std");
const linux = std.os.linux;

const alpine_repo = "http://dl-cdn.alpinelinux.org/alpine/v3.24";

fn poweroff() noreturn {
    linux.sync();
    _ = linux.reboot(.MAGIC1, .MAGIC2, .POWER_OFF, null);
    while (true) {}
}

fn writeStdout(io: std.Io, msg: []const u8) void {
    std.Io.File.stdout().writeStreamingAll(io, msg) catch {};
}

fn mountFs(source: ?[*:0]const u8, target: [*:0]const u8, fstype: ?[*:0]const u8, flags: u32, data: ?[*:0]const u8) bool {
    const data_addr: usize = if (data) |d| @intFromPtr(d) else 0;
    const rc = linux.mount(source, target, fstype, flags, data_addr);
    return linux.errno(rc) == .SUCCESS;
}

fn umountFs(target: [*:0]const u8) void {
    _ = linux.umount2(target, 0);
}

fn spawnWait(
    io: std.Io,
    argv: []const []const u8,
    cwd: std.process.Child.Cwd,
    env: *const std.process.Environ.Map,
    stdout_mode: std.process.SpawnOptions.StdIo,
    stderr_mode: std.process.SpawnOptions.StdIo,
) u8 {
    var child = std.process.spawn(io, .{
        .argv = argv,
        .cwd = cwd,
        .environ_map = env,
        .stdin = .ignore,
        .stdout = stdout_mode,
        .stderr = stderr_mode,
    }) catch return 127;
    const term = child.wait(io) catch return 127;
    return switch (term) {
        .exited => |code| code,
        else => 1,
    };
}

fn runQuiet(io: std.Io, env: *const std.process.Environ.Map, argv: []const []const u8) u8 {
    return spawnWait(io, argv, .inherit, env, .ignore, .ignore);
}

fn runInherit(io: std.Io, env: *const std.process.Environ.Map, argv: []const []const u8) u8 {
    return spawnWait(io, argv, .inherit, env, .inherit, .inherit);
}

fn fileExists(io: std.Io, path: []const u8) bool {
    std.Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

fn mkdirp(io: std.Io, path: []const u8) void {
    std.Io.Dir.cwd().createDirPath(io, path) catch {};
}

fn writeFile(io: std.Io, path: []const u8, data: []const u8) !void {
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = data });
}

fn runSetup(arena: std.mem.Allocator, io: std.Io, env: *std.process.Environ.Map) !void {
    try env.put("PATH", "/bin:/sbin:/usr/bin:/usr/sbin");
    try env.put("HOME", "/root");

    _ = runQuiet(io, env, &.{ "/bin/busybox", "--install", "-s" });

    mkdirp(io, "/proc");
    mkdirp(io, "/sys");
    mkdirp(io, "/dev");
    mkdirp(io, "/tmp");
    mkdirp(io, "/run");
    mkdirp(io, "/mnt/root");
    mkdirp(io, "/mnt/iso");

    _ = mountFs("proc", "/proc", "proc", 0, null);
    _ = mountFs("sysfs", "/sys", "sysfs", 0, null);
    _ = mountFs("devtmpfs", "/dev", "devtmpfs", 0, null);
    _ = mountFs("tmpfs", "/tmp", "tmpfs", 0, null);

    // Load virtio & filesystem drivers
    const modules = [_][]const u8{
        "virtio_pci",
        "virtio_mmio",
        "virtio_blk",
        "virtio_net",
        "ext4",
        "isofs",
        "loop",
        "squashfs",
    };
    for (modules) |m| {
        _ = runQuiet(io, env, &.{ "/bin/busybox", "modprobe", m });
    }

    // Bring up networking via QEMU SLIRP static config (10.0.2.15, gw 10.0.2.2, dns 10.0.2.3)
    _ = runQuiet(io, env, &.{ "/bin/busybox", "ip", "link", "set", "lo", "up" });
    _ = runQuiet(io, env, &.{ "/bin/busybox", "ifconfig", "eth0", "10.0.2.15", "netmask", "255.255.255.0", "up" });
    _ = runQuiet(io, env, &.{ "/bin/busybox", "route", "add", "default", "gw", "10.0.2.2" });
    try writeFile(io, "/etc/resolv.conf", "nameserver 10.0.2.3\n");

    // Wait up to 10s for virtio disk /dev/vda
    var tries: usize = 0;
    while (tries < 10) : (tries += 1) {
        if (fileExists(io, "/dev/vda")) break;
        io.sleep(.fromSeconds(1), .awake) catch {};
    }

    // Mount Alpine ISO
    if (!mountFs("/dev/vdb", "/mnt/iso", "iso9660", linux.MS.RDONLY, null)) {
        _ = mountFs("/dev/sr0", "/mnt/iso", "iso9660", linux.MS.RDONLY, null);
    }

    mkdirp(io, "/etc/apk/keys");
    const repos = alpine_repo ++ "/main\n" ++ alpine_repo ++ "/community\n";
    try writeFile(io, "/etc/apk/repositories", repos);

    // Format /dev/vda as ext4 and mount at /mnt/root
    const apk_bin = if (fileExists(io, "/sbin/apk")) "/sbin/apk" else "/usr/sbin/apk";
    if (spawnWait(io, &.{ apk_bin, "--initdb", "add", "--no-cache", "--allow-untrusted", "e2fsprogs" }, .inherit, env, .ignore, .inherit) != 0) {
        writeStdout(io, "[qemu-setup] Failed to install e2fsprogs\n");
        return;
    }
    if (runInherit(io, env, &.{ "/sbin/mkfs.ext4", "-q", "-F", "/dev/vda" }) != 0) {
        writeStdout(io, "[qemu-setup] mkfs.ext4 failed\n");
        return;
    }
    if (!mountFs("/dev/vda", "/mnt/root", "ext4", 0, null)) {
        writeStdout(io, "[qemu-setup] Failed to mount /dev/vda\n");
        return;
    }

    mkdirp(io, "/mnt/root/etc/apk/keys");
    _ = runQuiet(io, env, &.{ "/bin/busybox", "cp", "-a", "/etc/apk/keys/.", "/mnt/root/etc/apk/keys/" });
    try writeFile(io, "/mnt/root/etc/apk/repositories", repos);

    writeStdout(io, "[qemu-setup] Installing alpine-base, gcompat, and wine...\n");
    if (spawnWait(io, &.{
        apk_bin,
        "--root",
        "/mnt/root",
        "--initdb",
        "--allow-untrusted",
        "add",
        "--no-cache",
        "alpine-base",
        "gcompat",
        "wine",
    }, .inherit, env, .ignore, .inherit) != 0) {
        writeStdout(io, "[qemu-setup] Failed to install alpine-base, gcompat, and wine\n");
        return;
    }

    // Copy kernel modules matching the ISO's vmlinuz-virt from modloop-virt (includes 9pnet_virtio & 9p)
    mkdirp(io, "/mnt/modloop");
    mkdirp(io, "/mnt/root/lib/modules");
    _ = runQuiet(io, env, &.{ "/bin/busybox", "mount", "-t", "squashfs", "-o", "loop", "/mnt/iso/boot/modloop-virt", "/mnt/modloop" });
    _ = runQuiet(io, env, &.{ "/bin/busybox", "cp", "-a", "/mnt/modloop/modules/.", "/mnt/root/lib/modules/" });
    umountFs("/mnt/modloop");

    // Remove 32-bit WoW64 files so Wine initializes fast & cleanly in 64-bit mode
    std.Io.Dir.cwd().deleteTree(io, "/mnt/root/usr/lib/wine/i386-windows") catch {};

    // Pre-initialize Wine prefix inside the guest image
    _ = mountFs("/dev", "/mnt/root/dev", null, linux.MS.BIND, null);
    _ = mountFs("/proc", "/mnt/root/proc", null, linux.MS.BIND, null);
    _ = mountFs("/sys", "/mnt/root/sys", null, linux.MS.BIND, null);
    writeStdout(io, "[qemu-setup] Pre-initializing Wine prefix...\n");
    _ = runQuiet(io, env, &.{
        "/bin/busybox",
        "chroot",
        "/mnt/root",
        "/usr/bin/env",
        "HOME=/root",
        "WINEDEBUG=-all",
        "/usr/bin/wine",
        "wineboot",
        "--init",
    });
    _ = runQuiet(io, env, &.{
        "/bin/busybox",
        "chroot",
        "/mnt/root",
        "/usr/bin/env",
        "HOME=/root",
        "WINEDEBUG=-all",
        "/usr/bin/wineserver",
        "-k",
    });
    umountFs("/mnt/root/sys");
    umountFs("/mnt/root/proc");
    umountFs("/mnt/root/dev");

    // Install this pure-Zig PID 1 binary into /mnt/root/sbin/mojo-init
    mkdirp(io, "/mnt/root/sbin");
    mkdirp(io, "/mnt/root/mnt/dist");
    const self_bytes = try std.Io.Dir.cwd().readFileAlloc(io, "/sbin/mojo-init", arena, .unlimited);
    try writeFile(io, "/mnt/root/sbin/mojo-init", self_bytes);
    _ = linux.chmod("/mnt/root/sbin/mojo-init", 0o755);

    umountFs("/mnt/root");
    writeStdout(io, "---SETUP_OK---\n");
}

fn runMojo(arena: std.mem.Allocator, io: std.Io, env: *std.process.Environ.Map, cmdline: []const u8) !void {
    try env.put("PATH", "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin");
    try env.put("HOME", "/root");

    _ = mountFs(null, "/", null, linux.MS.REMOUNT, null);
    mkdirp(io, "/proc");
    mkdirp(io, "/sys");
    mkdirp(io, "/dev");
    mkdirp(io, "/tmp");
    mkdirp(io, "/run");
    mkdirp(io, "/mnt/dist");

    _ = mountFs("proc", "/proc", "proc", 0, null);
    _ = mountFs("sysfs", "/sys", "sysfs", 0, null);
    _ = mountFs("devtmpfs", "/dev", "devtmpfs", 0, null);
    _ = mountFs("tmpfs", "/tmp", "tmpfs", 0, null);

    const modules = [_][]const u8{ "virtio_pci", "virtio_mmio", "9pnet", "9pnet_virtio", "9p" };
    for (modules) |m| {
        _ = runQuiet(io, env, &.{ "/sbin/modprobe", m });
    }

    _ = mountFs("dist", "/mnt/dist", "9p", linux.MS.RDONLY, "trans=virtio,version=9p2000.L,ro");

    var mojo_dir: []const u8 = "";
    var mojo_bin: []const u8 = "";
    var mojo_mode: []const u8 = "";

    var it = std.mem.tokenizeAny(u8, cmdline, " \t\r\n");
    while (it.next()) |tok| {
        if (std.mem.startsWith(u8, tok, "mojo_dir=")) {
            mojo_dir = tok["mojo_dir=".len..];
        } else if (std.mem.startsWith(u8, tok, "mojo_bin=")) {
            mojo_bin = tok["mojo_bin=".len..];
        } else if (std.mem.startsWith(u8, tok, "mojo_mode=")) {
            mojo_mode = tok["mojo_mode=".len..];
        }
    }

    writeStdout(io, "---MOJO_OUTPUT_BEGIN---\n");

    const work_dir = try std.fmt.allocPrint(arena, "/mnt/dist/{s}", .{mojo_dir});
    const bin_path = try std.fmt.allocPrint(arena, "./{s}", .{mojo_bin});

    var rc: u8 = 0;
    if (std.mem.eql(u8, mojo_mode, "windows")) {
        try env.put("WINEDEBUG", "-all");
        rc = spawnWait(io, &.{ "/usr/bin/wine", bin_path }, .{ .path = work_dir }, env, .inherit, .ignore);
        _ = runQuiet(io, env, &.{ "/usr/bin/wineserver", "-k" });
    } else {
        rc = spawnWait(io, &.{bin_path}, .{ .path = work_dir }, env, .inherit, .inherit);
    }

    const exit_line = try std.fmt.allocPrint(arena, "---MOJO_EXIT_CODE:{d}---\n", .{rc});
    writeStdout(io, exit_line);
}

pub fn main(init: std.process.Init) void {
    defer poweroff();

    const arena = init.arena.allocator();
    const io = init.io;

    // Mount /proc early so we can inspect /proc/cmdline for mojo_setup=1
    mkdirp(io, "/proc");
    _ = mountFs("proc", "/proc", "proc", 0, null);

    const cmdline = std.Io.Dir.cwd().readFileAlloc(io, "/proc/cmdline", arena, .unlimited) catch "";

    if (std.mem.indexOf(u8, cmdline, "mojo_setup=1") != null) {
        runSetup(arena, io, init.environ_map) catch |err| {
            const msg = std.fmt.allocPrint(arena, "[qemu-setup] error: {s}\n", .{@errorName(err)}) catch "[qemu-setup] error\n";
            writeStdout(io, msg);
        };
    } else {
        runMojo(arena, io, init.environ_map, cmdline) catch |err| {
            const msg = std.fmt.allocPrint(arena, "[mojo-init] error: {s}\n", .{@errorName(err)}) catch "[mojo-init] error\n";
            writeStdout(io, msg);
        };
    }
}
