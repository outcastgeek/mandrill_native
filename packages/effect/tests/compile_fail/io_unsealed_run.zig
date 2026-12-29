const fx = @import("effect");

const control_id = fx.io.IoDomainId.named("control");
const region_id = fx.memory.RegionId.named("io_region");

const io_plan = fx.io.comptimeIoPlan(1, .{
    .domains = .{
        .{
            .id = control_id,
            .kind = .threaded,
            .capabilities = .{ .threaded = true, .control = true },
            .region = region_id,
            .maximum_owned = 4,
        },
    },
    .control = control_id,
});

const Env = struct {
    io: fx.io.PreparingIo(1, io_plan),
};

pub fn main() void {
    const env: Env = undefined;
    const program = fx.Effect(u32, void, Env).succeed(7);
    _ = fx.run(&env, program);
}
