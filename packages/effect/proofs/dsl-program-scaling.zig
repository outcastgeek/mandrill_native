const std = @import("std");
const fx = @import("effect");
const p = fx.dsl.program;

const Env = struct { input: u32 };

fn read(ctx: anytype) u32 {
    return ctx.env.input;
}

fn next(comptime prev: []const u8) fn (anytype) u32 {
    return struct {
        fn step(ctx: anytype) u32 {
            return @field(ctx, prev) +% 1;
        }
    }.step;
}

fn buildSteps(comptime count: usize) type {
    const val = comptime blk: {
        @setEvalBranchQuota(20_000);
        const first = p.native("s0", .{ .run = read });
        var types: [count]type = undefined;
        types[0] = @TypeOf(first);
        var prev: []const u8 = "s0";
        for (1..count) |i| {
            const name = std.fmt.comptimePrint("s{d}", .{i});
            types[i] = @TypeOf(p.native(name, .{ .run = next(prev) }));
            prev = name;
        }
        var out: @Tuple(&types) = undefined;
        out[0] = first;
        for (1..count) |i| {
            out[i] = .{};
        }
        break :blk out;
    };
    return struct {
        fn steps() @TypeOf(val) {
            return val;
        }
    };
}

const sixteen = p.compile(void, void, Env, buildSteps(16).steps());
const sixty_four = p.compile(void, void, Env, buildSteps(64).steps());

test "PERF-04 INF-11 sixteen and sixty four native bindings compile under the default quota and run without an environment allocator" {
    inline for (.{ sixteen, sixty_four }, .{ 16, 64 }) |Compiled, count| {
        const input: void = {};
        const described = Compiled.toEffect(&input);
        comptime if (@TypeOf(described) != fx.Effect(u32, void, Env)) @compileError("scaled native descriptions must retain exact Effect");
        for ([_]u32{ 0, 1, 17, std.math.maxInt(u32) }) |val| {
            const env: Env = .{ .input = val };
            var result = fx.run(&env, described);
            defer result.deinit();
            try std.testing.expectEqual(val +% @as(u32, count - 1), result.success);
        }
    }
}
