const fx = @import("effect");

const control_id = fx.io.IoDomainId.named("control");
const evented_id = fx.io.IoDomainId.named("evented");
const region_id = fx.memory.RegionId.named("io_region");

const io_plan = fx.io.comptimeIoPlan(2, .{
    .domains = .{
        .{
            .id = control_id,
            .kind = .threaded,
            .capabilities = .{ .threaded = true, .control = true },
            .region = region_id,
            .maximum_owned = 4,
        },
        .{
            .id = evented_id,
            .kind = .evented,
            .capabilities = .{ .evented = true },
            .region = region_id,
            .maximum_owned = 4,
        },
    },
    .control = control_id,
});

const Env = struct {
    io: fx.io.IoTopology(2, io_plan),
};

fn work(_: *const Env) fx.Exit(u32, void) {
    return .{ .success = 1 };
}

pub fn main() void {
    const program = fx.dsl.io.onCpu(evented_id, u32, void, Env, work);
    _ = program;
}
