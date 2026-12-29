const fx = @import("effect");
const R = struct { memory: fx.memory.Memory, work_region: fx.memory.RegionId = fx.memory.RegionId.named("work") };
fn initialize(_: *const R) u32 {
    return 0;
}
fn finish(value: *u32, _: *const R) u32 {
    return value.*;
}
fn step(_: *u32, _: u32, _: *const R) fx.dsl.streams.Control {
    return .proceed;
}
const range = fx.dsl.streams.Range(u32).init(0, 3);
const source = fx.dsl.streams.range(u32, void, R, &range);
pub fn main() void {
    _ = fx.dsl.streams.fold(&source, .{ .initialize = initialize, .step = step, .finish = finish });
}
