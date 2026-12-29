const fx = @import("effect");
const Capture = struct {
    pub const effect_owned_payload = true;
    bytes: fx.OwnedSlice(u8),
};
pub fn main() void {
    _ = fx.dsl.ownership.Capture(Capture);
}
