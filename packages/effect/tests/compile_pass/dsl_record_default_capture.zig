const std = @import("std");
const fx = @import("effect");
const Env = struct { memory: fx.memory.Memory, work_region: fx.memory.RegionId = fx.memory.RegionId.named("work"), cleanup_region: fx.memory.RegionId = fx.memory.RegionId.named("cleanup") };
const Wrapped = fx.dsl.ownership.Capture(i64);
const codec = fx.PureCodec(Wrapped, std.json.Value).init(struct {
    fn decode(input: *const std.json.Value) fx.Result(Wrapped, fx.SchemaIssue.Issue) {
        return .{ .ok = .{ .value = input.integer } };
    }
}.decode, struct {
    fn encode(value: *const Wrapped) fx.Result(std.json.Value, fx.SchemaIssue.Issue) {
        return .{ .ok = .{ .integer = value.value } };
    }
}.encode);
fn default(_: *const Env) Wrapped {
    return .{ .value = 7 };
}
pub fn main() void {
    const Record = fx.dsl.schemaRecord(Env, .{ .fields = .{ .answer = .{ .codec = codec, .presence = .defaulted, .default = default } }, .policy = .{ .unknown_fields = .reject, .duplicate_fields = .reject, .issues = .first } });
    _ = Record.decode;
}
