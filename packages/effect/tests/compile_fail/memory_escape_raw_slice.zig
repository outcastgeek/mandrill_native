const fx = @import("effect");

pub fn main() void {
    const unit: void = {};
    const program = fx.Effect([]const u8, void, void).succeed("borrowed");
    _ = fx.run(&unit, program);
}
