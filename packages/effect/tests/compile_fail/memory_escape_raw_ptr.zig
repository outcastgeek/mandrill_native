const fx = @import("effect");

pub fn main() void {
    const unit: void = {};
    const value: u32 = 42;
    const program = fx.Effect(*const u32, void, void).succeed(&value);
    _ = fx.run(&unit, program);
}
