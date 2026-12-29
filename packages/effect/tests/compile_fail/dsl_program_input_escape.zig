const fx = @import("effect");
const p = fx.dsl.program;

const E = enum { expected };
const R = void;

fn escapeInput(_: anytype) p.BorrowedInput(u32) {
    return .{ .value = 7 };
}

const Escaping = p.compile(void, E, R, .{
    p.native("leak", .{ .run = escapeInput }),
});

pub fn main() void {
    _ = Escaping;
}
