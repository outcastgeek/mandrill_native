const fx = @import("effect");

const control_id = fx.io.IoDomainId.named("control");
const net_id = fx.io.IoDomainId.named("net");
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
            .id = net_id,
            .kind = .evented,
            .capabilities = .{ .evented = true, .cpu_parallel = true },
            .region = region_id,
            .maximum_owned = 4,
        },
    },
    .control = control_id,
});

pub fn main() void {
    _ = io_plan;
}
