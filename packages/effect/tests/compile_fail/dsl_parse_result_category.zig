const fx = @import("effect");
const Env = struct { memory: fx.memory.Memory, work_region: fx.memory.RegionId = fx.memory.RegionId.named("work"), cleanup_region: fx.memory.RegionId = fx.memory.RegionId.named("cleanup") };
const Record = fx.dsl.schemaRecord(Env, .{ .fields = .{ .number = .{ .codec = fx.JsonCodec.signed_integer, .presence = .required } }, .policy = .{ .unknown_fields = .reject, .duplicate_fields = .reject, .issues = .first } });
const budget: fx.SchemaBuilder.ParseLimits = .{ .max_document_bytes = 64, .max_depth = 4, .max_value_bytes = 32 };
fn text() []const u8 {
    return "{}";
}
const Fake = struct {
    pub const Decoded = u32;
    pub const Environment = Env;
    pub fn parseBytesDirect(_: *const Env, _: []const u8, _: fx.SchemaBuilder.ParseLimits) fx.Exit(u32, fx.SchemaIssue.Issue) {
        return .{ .success = 7 };
    }
};
pub fn main() void {
    const env: Env = .{ .memory = undefined };
    _ = fx.dsl.parseSchema(&env, @as(void, {}), .{ .schema = Fake, .text = text, .limits = budget });
}
