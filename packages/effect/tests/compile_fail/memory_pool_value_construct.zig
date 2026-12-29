const fx = @import("effect");

pub fn main() void {
    const Inner = fx.memory.SlotPool(u32).Inner;
    var backing: Inner = undefined;
    _ = &backing;
}
