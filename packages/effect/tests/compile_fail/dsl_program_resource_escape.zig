const fx = @import("effect");
const p = fx.dsl.program;

const E = enum { expected };
const R = void;

fn acquire(_: anytype) fx.Effect(u32, E, R) {
    return fx.Effect(u32, E, R).succeed(1);
}

fn release(_: u32) fx.Effect(void, E, R) {
    return fx.Effect(void, E, R).succeed({});
}

const Escaping = p.compile(void, E, R, .{
    p.resource("lease", .{ .acquire = acquire, .release = release }),
});

pub fn main() void {
    _ = Escaping;
}
