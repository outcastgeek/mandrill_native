const fx = @import("effect");

const domain_a = fx.io.IoDomainId.named("domain_a");
const domain_b = fx.io.IoDomainId.named("domain_b");
const region_id = fx.memory.RegionId.named("io_region");

const io_plan = fx.io.comptimeIoPlan(2, .{
    .domains = .{
        .{
            .id = domain_a,
            .kind = .threaded,
            .capabilities = .{ .threaded = true, .control = true },
            .region = region_id,
            .maximum_owned = 4,
        },
        .{
            .id = domain_b,
            .kind = .threaded,
            .capabilities = .{ .threaded = true, .cpu_parallel = true },
            .region = region_id,
            .maximum_owned = 4,
        },
    },
    .control = domain_a,
});

const Env = struct {
    io: fx.io.IoTopology(2, io_plan),
};

const eff = fx.Effect(u32, void, Env).succeed(1);

pub fn main() void {
    var scope_b: fx.Scope(void, domain_b) = undefined;
    _ = eff.fork(domain_a, &scope_b);
}
