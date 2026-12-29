const fx = @import("effect");

const Forged = struct {
    pub const AlreadyOwnedResource = *const u8;
    ptr: *const u8,
};

pub fn main() void {
    comptime fx.dsl.ownership.validate(Forged);
}
