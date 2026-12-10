//! Seeds standalone mpkgs/asgi Cargo.lock files from the workspace Cargo.lock
//! so offline cross-target builds stay aligned with untouched crates/*.
const std = @import("std");

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(gpa);
    defer gpa.free(args);
    if (args.len < 3) {
        std.debug.print("usage: seed_cargo_lock <workspace-lock> <target-lock>...\n", .{});
        return error.InvalidArguments;
    }
    const src_path = args[1];
    const data = try std.Io.Dir.cwd().readFileAlloc(io, src_path, gpa, .unlimited);
    defer gpa.free(data);

    for (args[2..]) |dst_path| {
        if (std.Io.Dir.cwd().access(io, dst_path, .{})) |_| {
            continue;
        } else |_| {}
        if (std.fs.path.dirname(dst_path)) |parent| {
            try std.Io.Dir.cwd().createDirPath(io, parent);
        }
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = dst_path, .data = data });
    }
}
