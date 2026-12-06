const std = @import("std");
const builtin = @import("builtin");

const alpine_branch = "v3.24";
const alpine_ver = "3.24.4";

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);

    if (args.len < 2) {
        try printUsage(io);
        std.process.exit(1);
    }

    const cmd = args[1];
    if (std.mem.eql(u8, cmd, "setup")) {
        if (args.len < 4) {
            try printUsage(io);
            std.process.exit(1);
        }
        try setupArch(arena, io, args[2], args[3]);
    } else if (std.mem.eql(u8, cmd, "run")) {
        if (args.len < 7) {
            try printUsage(io);
            std.process.exit(1);
        }
        try runTarget(arena, io, args[2], args[3], args[4], args[5], args[6]);
    } else if (std.mem.eql(u8, cmd, "list")) {
        try listTargets(io, args[2..]);
    } else {
        try printUsage(io);
        std.process.exit(1);
    }
}

fn printUsage(io: std.Io) !void {
    try std.Io.File.stderr().writeStreamingAll(
        io,
        "Usage: qemu-runner {setup <arch> <guest_init_bin>|run <arch> <guest_init_bin> <linux|android|windows> <out_dir> <binary>}\n",
    );
}

fn listTargets(io: std.Io, items: []const [:0]const u8) !void {
    const stdout = std.Io.File.stdout();
    for (items) |line| {
        try stdout.writeStreamingAll(io, line);
        try stdout.writeStreamingAll(io, "\n");
    }
}

fn fileExists(io: std.Io, path: []const u8) bool {
    std.Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

fn appendMachineArgs(argv: *std.ArrayList([]const u8), arena: std.mem.Allocator, io: std.Io, arch: []const u8) !void {
    if (std.mem.eql(u8, arch, "aarch64")) {
        if (builtin.os.tag == .macos and builtin.cpu.arch == .aarch64) {
            try argv.appendSlice(arena, &.{ "-M", "virt", "-accel", "hvf", "-cpu", "host" });
        } else if (builtin.os.tag == .linux and builtin.cpu.arch == .aarch64 and fileExists(io, "/dev/kvm")) {
            try argv.appendSlice(arena, &.{ "-M", "virt", "-accel", "kvm", "-cpu", "host" });
        } else {
            try argv.appendSlice(arena, &.{ "-M", "virt", "-cpu", "max" });
        }
    } else {
        if (builtin.os.tag == .macos and builtin.cpu.arch == .x86_64) {
            try argv.appendSlice(arena, &.{ "-M", "q35", "-accel", "hvf", "-cpu", "host" });
        } else if (builtin.os.tag == .linux and builtin.cpu.arch == .x86_64 and fileExists(io, "/dev/kvm")) {
            try argv.appendSlice(arena, &.{ "-M", "q35", "-accel", "kvm", "-cpu", "host" });
        } else {
            try argv.appendSlice(arena, &.{ "-M", "q35", "-cpu", "max" });
        }
    }
}

fn consoleDev(arch: []const u8) []const u8 {
    return if (std.mem.eql(u8, arch, "aarch64")) "ttyAMA0" else "ttyS0";
}

fn runChecked(arena: std.mem.Allocator, io: std.Io, argv: []const []const u8) !void {
    const res = try std.process.run(arena, io, .{ .argv = argv });
    switch (res.term) {
        .exited => |code| if (code == 0) return,
        else => {},
    }
    try std.Io.File.stderr().writeStreamingAll(io, res.stderr);
    std.process.exit(1);
}

fn appendCpioNewcEntry(buf: *std.ArrayList(u8), arena: std.mem.Allocator, name: []const u8, mode: u32, data: []const u8) !void {
    const name_size = name.len + 1;
    var header: [110]u8 = undefined;
    _ = std.fmt.bufPrint(
        &header,
        "070701" ++
            "00000001" ++ // ino
            "{x:0>8}" ++ // mode
            "00000000" ++ // uid
            "00000000" ++ // gid
            "00000001" ++ // nlink
            "00000000" ++ // mtime
            "{x:0>8}" ++ // filesize
            "00000000" ++ // devmajor
            "00000000" ++ // devminor
            "00000000" ++ // rdevmajor
            "00000000" ++ // rdevminor
            "{x:0>8}" ++ // namesize
            "00000000", // check
        .{ mode, data.len, name_size },
    ) catch unreachable;

    try buf.appendSlice(arena, &header);
    try buf.appendSlice(arena, name);
    try buf.append(arena, 0);
    while (buf.items.len % 4 != 0) try buf.append(arena, 0);

    try buf.appendSlice(arena, data);
    while (buf.items.len % 4 != 0) try buf.append(arena, 0);
}

fn setupArch(arena: std.mem.Allocator, io: std.Io, arch: []const u8, guest_init_bin: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    const dir = try std.fmt.allocPrint(arena, ".qemu/{s}", .{arch});
    const marker = try std.fmt.allocPrint(arena, "{s}/.ready-v4", .{dir});
    const rootfs = try std.fmt.allocPrint(arena, "{s}/rootfs.qcow2", .{dir});
    const kernel = try std.fmt.allocPrint(arena, "{s}/boot/vmlinuz-virt", .{dir});
    const initramfs = try std.fmt.allocPrint(arena, "{s}/boot/initramfs-virt", .{dir});

    if (fileExists(io, marker) and fileExists(io, rootfs) and fileExists(io, kernel) and fileExists(io, initramfs)) {
        return;
    }

    const stdout = std.Io.File.stdout();
    const boot_dir = try std.fmt.allocPrint(arena, "{s}/boot", .{dir});
    try cwd.createDirPath(io, boot_dir);

    const iso = try std.fmt.allocPrint(arena, "{s}/alpine-virt.iso", .{dir});
    if (!fileExists(io, iso)) {
        const msg = try std.fmt.allocPrint(arena, "[qemu-setup:{s}] Downloading Alpine {s} ({s})...\n", .{ arch, alpine_ver, arch });
        try stdout.writeStreamingAll(io, msg);
        const url = try std.fmt.allocPrint(
            arena,
            "https://dl-cdn.alpinelinux.org/alpine/{s}/releases/{s}/alpine-virt-{s}-{s}.iso",
            .{ alpine_branch, arch, alpine_ver, arch },
        );
        try runChecked(arena, io, &.{ "curl", "-fsSL", "-o", iso, url });
    }

    try stdout.writeStreamingAll(io, try std.fmt.allocPrint(arena, "[qemu-setup:{s}] Extracting kernel and initramfs...\n", .{arch}));
    try runChecked(arena, io, &.{ "tar", "-xf", iso, "-C", dir, "boot/vmlinuz-virt", "boot/initramfs-virt" });

    try stdout.writeStreamingAll(io, try std.fmt.allocPrint(arena, "[qemu-setup:{s}] Creating 2G sparse rootfs.qcow2...\n", .{arch}));
    cwd.deleteFile(io, rootfs) catch {};
    try runChecked(arena, io, &.{ "qemu-img", "create", "-q", "-f", "qcow2", rootfs, "2G" });

    // Concatenate Alpine's initramfs-virt with an uncompressed newc cpio containing our pure-Zig /sbin/mojo-init binary
    const base_initrd = try cwd.readFileAlloc(io, initramfs, arena, .unlimited);
    const guest_init_bytes = try cwd.readFileAlloc(io, guest_init_bin, arena, .unlimited);

    var combined: std.ArrayList(u8) = .empty;
    try combined.appendSlice(arena, base_initrd);
    while (combined.items.len % 4 != 0) try combined.append(arena, 0);
    try appendCpioNewcEntry(&combined, arena, "sbin", 0o040755, "");
    try appendCpioNewcEntry(&combined, arena, "sbin/mojo-init", 0o100755, guest_init_bytes);
    try appendCpioNewcEntry(&combined, arena, "TRAILER!!!", 0, "");

    const initrd_setup = try std.fmt.allocPrint(arena, "{s}/initrd-setup.img", .{dir});
    try cwd.writeFile(io, .{ .sub_path = initrd_setup, .data = combined.items });

    try stdout.writeStreamingAll(io, try std.fmt.allocPrint(arena, "[qemu-setup:{s}] Provisioning QEMU guest image (one-time setup)...\n", .{arch}));

    const qemu_bin = try std.fmt.allocPrint(arena, "qemu-system-{s}", .{arch});
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(arena, qemu_bin);
    try appendMachineArgs(&argv, arena, io, arch);
    try argv.appendSlice(arena, &.{
        "-m",      "1024M",
        "-smp",    "2",
        "-nographic",
        "-no-reboot",
        "-kernel", kernel,
        "-initrd", initrd_setup,
        "-drive",  try std.fmt.allocPrint(arena, "file={s},format=qcow2,if=virtio", .{rootfs}),
        "-drive",  try std.fmt.allocPrint(arena, "file={s},format=raw,if=virtio,readonly=on", .{iso}),
        "-netdev", "user,id=n0",
        "-device", "virtio-net-pci,netdev=n0",
        "-append", try std.fmt.allocPrint(arena, "console={s} quiet panic=-1 rdinit=/sbin/mojo-init mojo_setup=1", .{consoleDev(arch)}),
    });

    const res = try std.process.run(arena, io, .{ .argv = argv.items });
    try stdout.writeStreamingAll(io, res.stdout);

    if (std.mem.indexOf(u8, res.stdout, "---SETUP_OK---") == null) {
        try std.Io.File.stderr().writeStreamingAll(io, res.stderr);
        try std.Io.File.stderr().writeStreamingAll(io, try std.fmt.allocPrint(arena, "[qemu-setup:{s}] Setup failed!\n", .{arch}));
        std.process.exit(1);
    }

    cwd.deleteFile(io, initrd_setup) catch {};
    cwd.deleteFile(io, iso) catch {};
    try cwd.writeFile(io, .{ .sub_path = marker, .data = "ok\n" });
    try stdout.writeStreamingAll(io, try std.fmt.allocPrint(arena, "[qemu-setup:{s}] Ready!\n", .{arch}));
}

fn stripCrAndAnsi(arena: std.mem.Allocator, input: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < input.len) {
        const c = input[i];
        if (c == '\r') {
            i += 1;
            continue;
        }
        if (c == 0x1b and i + 1 < input.len and input[i + 1] == '[') {
            i += 2;
            while (i < input.len) : (i += 1) {
                const ch = input[i];
                if ((ch >= 'A' and ch <= 'Z') or (ch >= 'a' and ch <= 'z')) {
                    i += 1;
                    break;
                }
            }
            continue;
        }
        try out.append(arena, c);
        i += 1;
    }
    return out.items;
}

fn runTarget(
    arena: std.mem.Allocator,
    io: std.Io,
    arch: []const u8,
    guest_init_bin: []const u8,
    mode: []const u8,
    out_dir: []const u8,
    bin_name: []const u8,
) !void {
    try setupArch(arena, io, arch, guest_init_bin);

    const cwd = std.Io.Dir.cwd();
    const dist_abs = try cwd.realPathFileAlloc(io, "dist", arena);
    const dir = try std.fmt.allocPrint(arena, ".qemu/{s}", .{arch});
    const qemu_bin = try std.fmt.allocPrint(arena, "qemu-system-{s}", .{arch});

    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(arena, qemu_bin);
    try appendMachineArgs(&argv, arena, io, arch);
    try argv.appendSlice(arena, &.{
        "-m",      "1024M",
        "-smp",    "2",
        "-nographic",
        "-no-reboot",
        "-snapshot",
        "-kernel", try std.fmt.allocPrint(arena, "{s}/boot/vmlinuz-virt", .{dir}),
        "-initrd", try std.fmt.allocPrint(arena, "{s}/boot/initramfs-virt", .{dir}),
        "-drive",  try std.fmt.allocPrint(arena, "file={s}/rootfs.qcow2,format=qcow2,if=virtio", .{dir}),
        "-virtfs", try std.fmt.allocPrint(arena, "local,path={s},mount_tag=dist,security_model=none,readonly=on", .{dist_abs}),
        "-append", try std.fmt.allocPrint(
            arena,
            "root=/dev/vda rootfstype=ext4 rw console={s} quiet loglevel=0 panic=-1 init=/sbin/mojo-init mojo_dir={s} mojo_bin={s} mojo_mode={s}",
            .{ consoleDev(arch), out_dir, bin_name, mode },
        ),
    });

    const res = try std.process.run(arena, io, .{ .argv = argv.items });

    const begin_marker = "---MOJO_OUTPUT_BEGIN---";
    const end_marker = "---MOJO_EXIT_CODE:";

    const begin_idx = std.mem.indexOf(u8, res.stdout, begin_marker) orelse {
        try std.Io.File.stderr().writeStreamingAll(io, "QEMU execution failed (no output marker). Raw log:\n");
        try std.Io.File.stderr().writeStreamingAll(io, res.stdout);
        try std.Io.File.stderr().writeStreamingAll(io, res.stderr);
        std.process.exit(1);
    };

    var body_start = begin_idx + begin_marker.len;
    if (body_start < res.stdout.len and res.stdout[body_start] == '\r') body_start += 1;
    if (body_start < res.stdout.len and res.stdout[body_start] == '\n') body_start += 1;

    const end_rel = std.mem.indexOf(u8, res.stdout[body_start..], end_marker) orelse {
        try std.Io.File.stderr().writeStreamingAll(io, "QEMU execution failed (no exit code captured). Raw log:\n");
        try std.Io.File.stderr().writeStreamingAll(io, res.stdout);
        try std.Io.File.stderr().writeStreamingAll(io, res.stderr);
        std.process.exit(1);
    };

    const body = res.stdout[body_start .. body_start + end_rel];
    const cleaned = try stripCrAndAnsi(arena, body);
    try std.Io.File.stdout().writeStreamingAll(io, cleaned);

    const rc_start = body_start + end_rel + end_marker.len;
    const rc_end_rel = std.mem.indexOf(u8, res.stdout[rc_start..], "---") orelse {
        try std.Io.File.stderr().writeStreamingAll(io, "QEMU execution failed (malformed exit code marker).\n");
        std.process.exit(1);
    };
    const rc_str = std.mem.trim(u8, res.stdout[rc_start .. rc_start + rc_end_rel], " \r\n\t");
    const rc = std.fmt.parseInt(u8, rc_str, 10) catch 1;
    if (rc != 0) std.process.exit(rc);
}
