//! Source-driven scheduling roles lower to the canonical `services/schedule.zig`,
//! `core/combinators.zig`, and `core/concurrency.zig` authorities.
const std = @import("std");
const effects = @import("../core/effect.zig");
const schedules = @import("../services/schedule.zig");
const outcomes = @import("../core/outcome.zig");
const concurrency = @import("../core/concurrency.zig");
const combinators = @import("../core/combinators.zig");
const core_resources = @import("../core/resources.zig");
const io_types = @import("../io/types.zig");
const inference = @import("inference.zig");
const roles = @import("roles.zig");
const ownership = @import("ownership.zig");
const rt = @import("../runtime/state.zig");
const diagnostics = @import("../runtime/diagnostics.zig");

const RandomService = @import("../services/clock.zig").Random;

fn requireRandomEnvironment(comptime R: type) void {
    comptime {
        if (R == void or @typeInfo(R) != .@"struct" or !@hasField(R, "random") or @FieldType(R, "random") != RandomService) {
            @compileError("Jittered scheduling requires environment .random: effect.Random");
        }
    }
}

fn sampleRandom(comptime R: type, env: *const R) f64 {
    comptime requireRandomEnvironment(R);
    return env.random.nextFloat();
}

fn addDuration(a: std.Io.Duration, b: std.Io.Duration) ?std.Io.Duration {
    if (b.nanoseconds < 0) return null;
    const sum = std.math.add(i96, a.nanoseconds, b.nanoseconds) catch return null;
    return .{ .nanoseconds = sum };
}

fn sleepDelay(state: *rt.State, delay: std.Io.Duration) bool {
    if (delay.nanoseconds <= 0) return !state.cancelled();
    const io = state.services.io orelse return !state.cancelled();
    io.sleep(delay, .awake) catch return false;
    return !state.cancelled();
}

fn Factory(comptime Source: type, comptime repeating: bool, comptime supplied: anytype) type {
    inference.requireEffect(Source, "schedule.source");
    roles.validate(roles.recordType(supplied), "schedule", &.{ "initialize", "step", "random" }, &.{"compose"});
    const E = Source.Error;
    const R = Source.Environment;
    const SelectedInput = if (repeating) Source.Success else E;
    const Initial = inference.unary(roles.get("initialize", supplied), *const R, "schedule.initialize");
    const is_effect = inference.isEffect(Initial);
    const is_exit = inference.isExit(Initial);
    const State = if (is_effect or is_exit) Initial.Success else Initial;
    ownership.validate(State);
    if (@typeInfo(State) == .error_union) @compileError("schedule.initialize native errors need an explicit Effect error mapper");
    if (is_effect and (Initial.Error != E or Initial.Environment != R)) @compileError("schedule.initialize Effect must match source E/R");
    if (is_exit and Initial.Error != E) @compileError("schedule.initialize Exit must match source E");
    if (@TypeOf(roles.get("random", supplied)) != bool) @compileError("schedule.random requires an explicit comptime bool");
    const with_env = inference.info(roles.get("step", supplied), "schedule.step").param_types.len == 5;
    const Decision = inference.result(roles.get("step", supplied), if (with_env) &.{ *State, SelectedInput, std.Io.Duration, f64, *const R } else &.{ *State, SelectedInput, std.Io.Duration, f64 }, "schedule.step");
    if (@typeInfo(Decision) != .@"union" or !@hasField(Decision, "stop") or Decision != schedules.Decision(@FieldType(Decision, "stop"))) @compileError("schedule.step requires exact Schedule.Decision(Output)");
    const TransitionOutput = @FieldType(Decision, "stop");
    const Stored = struct { value: State, environment: *const R };
    const Base = struct {
        pub const Input = SelectedInput;
        pub const Output = TransitionOutput;
        pub const uses_random = roles.get("random", supplied);
        state: Stored,

        pub fn step(self: *@This(), input: SelectedInput, elapsed: std.Io.Duration, sample: f64) schedules.Decision(TransitionOutput) {
            return if (comptime with_env)
                roles.get("step", supplied)(&self.state.value, input, elapsed, sample, self.state.environment)
            else
                roles.get("step", supplied)(&self.state.value, input, elapsed, sample);
        }
    };
    const composed = roles.has(roles.recordType(supplied), "compose");
    const Composed = if (composed) inference.continuation(roles.get("compose", supplied), Base, R, "schedule.compose") else Base;
    if (@typeInfo(Composed) != .@"struct" or !@hasDecl(Composed, "Input") or !@hasDecl(Composed, "Output") or !@hasDecl(Composed, "uses_random") or !@hasDecl(Composed, "step")) @compileError("schedule.compose requires the existing schedule interface");
    if (Composed.Input != SelectedInput or inference.result(Composed.step, &.{ *Composed, SelectedInput, std.Io.Duration, f64 }, "schedule.compose.step") != schedules.Decision(Composed.Output)) @compileError("schedule.compose must preserve the selected source input channel");
    ownership.validate(Composed);
    if (Composed.uses_random) {
        requireRandomEnvironment(R);
    }
    const Policy = struct {
        pub const effect_owned_payload = ownership.containsOwned(Composed);
        pub const Input = Base.Input;
        pub const Output = Composed.Output;
        pub const uses_random = Composed.uses_random;
        value: Composed,
        pub fn deinit(self: *@This()) void {
            ownership.discard(&self.value);
        }
        pub fn step(self: *@This(), input: Input, elapsed: std.Io.Duration, sample: f64) schedules.Decision(Output) {
            return self.value.step(input, elapsed, sample);
        }
    };
    const Result = if (is_effect or is_exit) effects.Effect(Policy, E, R) else Policy;
    return struct {
        pub const PolicyType = Policy;
        pub const has_effect_init = is_effect or is_exit;

        fn wrap(state: State, env: *const R) Policy {
            const base: Base = .{ .state = .{ .value = state, .environment = env } };
            return .{ .value = if (comptime composed) inference.call(roles.get("compose", supplied), base, env) else base };
        }
        fn select(env: *const R) Result {
            if (comptime is_effect) {
                const Initialize = effects.Effect(State, E, R);
                const Out = effects.Effect(Policy, E, R);
                const Initialization = struct {
                    const Frame = struct {
                        allocator: std.mem.Allocator,
                        parent: *Out.Job,
                        child: Initialize.Job = undefined,
                        result: outcomes.Exit(State, E) = undefined,
                        fn complete(_: *rt.State, data: ?*anyopaque) rt.Step {
                            const frame: *@This() = @ptrCast(@alignCast(data.?));
                            const parent = frame.parent;
                            const result = if (frame.result == .success)
                                outcomes.Exit(Policy, E){ .success = wrap(frame.result.success, parent.env) }
                            else
                                effects.recastFailureExit(Policy, E, frame.result);
                            frame.allocator.destroy(frame);
                            return parent.finish(result);
                        }
                    };
                    fn start(state: *rt.State, parent: *Out.Job) rt.Step {
                        const allocator = effects.resolveWorkAllocator(R, parent.env, state.services) orelse
                            return parent.finish(.{ .die = outcomes.Defect.init(.invalid_configuration, diagnostics.missing_runtime_storage) });
                        const frame = allocator.create(Frame) catch
                            return parent.finish(.{ .die = outcomes.Defect.out_of_memory(diagnostics.allocation_failed) });
                        frame.* = .{ .allocator = allocator, .parent = parent };
                        const initialized = roles.get("initialize", supplied)(parent.env);
                        frame.child = .{
                            .program = initialized,
                            .owned = initialized.ownership,
                            .inherited = state.services,
                            .env = parent.env,
                            .sink = .{
                                .output = &frame.result,
                                .next_step = .{ .data = frame, .advance = Frame.complete },
                            },
                        };
                        return frame.child.step();
                    }
                };
                return .{ .start = Initialization.start };
            } else if (comptime is_exit) {
                return effects.Effect(Policy, E, R).fromOutcome(struct {
                    fn run(current: *const R) outcomes.Exit(Policy, E) {
                        const initialized = roles.get("initialize", supplied)(current);
                        return if (initialized == .success)
                            .{ .success = wrap(initialized.success, current) }
                        else
                            effects.recastFailureExit(Policy, E, initialized);
                    }
                }.run);
            } else return wrap(roles.get("initialize", supplied)(env), env);
        }

        fn driveLoop(source: Source, env: *const R, state: *rt.State) outcomes.Exit(Source.Success, E) {
            if (state.services.io == null) {
                return .{ .die = outcomes.Defect.init(.provider_unavailable, diagnostics.provider_unavailable) };
            }
            const A = Source.Success;
            var policy: Policy = if (comptime is_effect or is_exit) blk: {
                var init_prog = select(env);
                defer init_prog.deinit();
                const init_exit = init_prog.runWithState(env, state);
                if (init_exit != .success) return effects.recastFailureExit(A, E, init_exit);
                break :blk init_exit.success;
            } else select(env);
            defer policy.deinit();

            var elapsed: std.Io.Duration = .zero;
            while (true) {
                if (state.cancelled()) return .interrupted;
                const attempt = source.runWithState(env, state);
                if (comptime !repeating) {
                    switch (attempt) {
                        .fail => |err| {
                            const sample: f64 = if (comptime Policy.uses_random) sampleRandom(R, env) else 0.0;
                            switch (policy.step(err, elapsed, sample)) {
                                .stop => |out_val| {
                                    var dropped_out = out_val;
                                    outcomes.discardPayload(&dropped_out);
                                    return .{ .fail = err };
                                },
                                .continue_with => |next| {
                                    var dropped_out = next.output;
                                    outcomes.discardPayload(&dropped_out);
                                    var dropped_err = err;
                                    outcomes.discardPayload(&dropped_err);
                                    if (!sleepDelay(state, next.delay)) return .interrupted;
                                    elapsed = addDuration(elapsed, next.delay) orelse
                                        return .{ .die = outcomes.Defect.init(.invalid_configuration, diagnostics.invalid_configuration) };
                                },
                                .invalid => |defect| {
                                    var dropped_err = err;
                                    outcomes.discardPayload(&dropped_err);
                                    return .{ .die = defect };
                                },
                            }
                        },
                        else => return attempt,
                    }
                } else {
                    switch (attempt) {
                        .success => |val| {
                            const sample: f64 = if (comptime Policy.uses_random) sampleRandom(R, env) else 0.0;
                            switch (policy.step(val, elapsed, sample)) {
                                .stop => |out_val| {
                                    var dropped_out = out_val;
                                    outcomes.discardPayload(&dropped_out);
                                    return .{ .success = val };
                                },
                                .continue_with => |next| {
                                    var dropped_out = next.output;
                                    outcomes.discardPayload(&dropped_out);
                                    var dropped_val = val;
                                    outcomes.discardPayload(&dropped_val);
                                    if (!sleepDelay(state, next.delay)) return .interrupted;
                                    elapsed = addDuration(elapsed, next.delay) orelse
                                        return .{ .die = outcomes.Defect.init(.invalid_configuration, diagnostics.invalid_configuration) };
                                },
                                .invalid => |defect| {
                                    var dropped_val = val;
                                    outcomes.discardPayload(&dropped_val);
                                    return .{ .die = defect };
                                },
                            }
                        },
                        else => return attempt,
                    }
                }
            }
        }
    };
}

pub fn retry(comptime source: anytype, comptime supplied: anytype) @TypeOf(source) {
    const Source = @TypeOf(source);
    const F = Factory(Source, false, supplied);
    return .{
        .ready = struct {
            fn ready(env: *const Source.Environment, _: Source.Value, state: *rt.State) outcomes.Exit(Source.Success, Source.Error) {
                return F.driveLoop(source, env, state);
            }
        }.ready,
    };
}

pub fn repeat(comptime source: anytype, comptime supplied: anytype) @TypeOf(source) {
    const Source = @TypeOf(source);
    const F = Factory(Source, true, supplied);
    return .{
        .ready = struct {
            fn ready(env: *const Source.Environment, _: Source.Value, state: *rt.State) outcomes.Exit(Source.Success, Source.Error) {
                return F.driveLoop(source, env, state);
            }
        }.ready,
    };
}

fn ownedPolicyEffect(comptime repeating: bool, source: anytype, env: anytype, comptime supplied: anytype) @TypeOf(source.*) {
    if (@typeInfo(@TypeOf(source)) != .pointer or @typeInfo(@TypeOf(source)).pointer.attrs.@"const") {
        @compileError(if (repeating) "repeatOwned requires a mutable consuming Effect source" else "retryOwned requires a mutable consuming Effect source");
    }
    const Source = @TypeOf(source.*);
    const R = Source.Environment;
    const F = Factory(Source, repeating, supplied);
    const svcs = rt.services(R, env);
    const work_alloc = effects.resolveWorkAllocator(R, env, svcs) orelse {
        source.deinit();
        return Source.die(outcomes.Defect.init(.invalid_configuration, diagnostics.missing_runtime_storage));
    };
    const Node = struct {
        header: rt.DescriptionNode,
        inner: Source,

        fn destroy(header: *rt.DescriptionNode) void {
            const node: *@This() = @alignCast(@fieldParentPtr("header", header));
            header.allocator.destroy(node);
        }

        fn ready(run_env: *const R, stored: Source.Value, state: *rt.State) outcomes.Exit(Source.Success, Source.Error) {
            const node: *const @This() = @ptrCast(@alignCast(stored.borrowed));
            return F.driveLoop(node.inner.borrow(), run_env, state);
        }
    };
    const node = work_alloc.create(Node) catch {
        source.deinit();
        return Source.die(outcomes.Defect.out_of_memory(diagnostics.allocation_failed));
    };
    node.* = .{
        .header = .{
            .concurrent_safe = source.concurrentSafe(),
            .previous = source.ownership,
            .allocator = work_alloc,
            .destroy = Node.destroy,
            .origin = .effect,
        },
        .inner = source.borrow(),
    };
    source.* = undefined;
    return .{
        .value = .{ .borrowed = @ptrCast(node) },
        .ready = Node.ready,
        .ownership = &node.header,
    };
}

pub fn retryOwned(source: anytype, env: anytype, comptime supplied: anytype) @TypeOf(source.*) {
    return ownedPolicyEffect(false, source, env, supplied);
}

pub fn repeatOwned(source: anytype, env: anytype, comptime supplied: anytype) @TypeOf(source.*) {
    return ownedPolicyEffect(true, source, env, supplied);
}

pub fn raceOn(comptime domain: io_types.IoDomainId, comptime left: anytype, comptime right: anytype) @TypeOf(left) {
    comptime inference.requireEffect(@TypeOf(left), "race.left");
    if (@TypeOf(left) != @TypeOf(right)) @compileError("race requires exact matching A/E/R; map or project explicitly");
    return concurrency.race(domain, left, right);
}

pub fn race(comptime left: anytype, comptime right: anytype) @TypeOf(left) {
    comptime inference.requireEffect(@TypeOf(left), "race.left");
    const domain = comptime core_resources.scopeDomainFor(@TypeOf(left).Environment);
    return raceOn(domain, left, right);
}

pub fn timeoutOn(comptime domain: io_types.IoDomainId, comptime source: anytype, comptime supplied: anytype) @TypeOf(source) {
    comptime roles.validate(roles.recordType(supplied), "timeout", &.{ "duration", "on_timeout" }, &.{});
    const Source = @TypeOf(source);
    comptime inference.requireEffect(Source, "timeout.source");
    if (inference.result(roles.get("on_timeout", supplied), &.{}, "timeout.on_timeout") != Source.Error) @compileError("timeout.on_timeout must return the exact source E");
    const Adapter = struct {
        fn timedOut() Source.Error {
            return roles.get("on_timeout", supplied)();
        }
    };
    if (comptime @TypeOf(roles.get("duration", supplied)) == std.Io.Duration) {
        if (comptime roles.get("duration", supplied).nanoseconds < 0) @compileError("timeout static duration must be non-negative");
        return concurrency.timeout(domain, roles.get("duration", supplied), Adapter.timedOut, source);
    }
    if (inference.unary(roles.get("duration", supplied), *const Source.Environment, "timeout.duration") != std.Io.Duration) @compileError("timeout.duration requires a Duration or a selector returning it");
    return .{
        .ready = struct {
            fn ready(env: *const Source.Environment, _: Source.Value, state: *rt.State) outcomes.Exit(Source.Success, Source.Error) {
                const dur = roles.get("duration", supplied)(env);
                if (dur.nanoseconds < 0) return .{ .die = outcomes.Defect.init(.invalid_configuration, diagnostics.invalid_configuration) };
                var timed = concurrency.timeout(domain, dur, Adapter.timedOut, source);
                defer timed.deinit();
                return timed.runWithState(env, state);
            }
        }.ready,
    };
}

pub fn timeout(comptime source: anytype, comptime supplied: anytype) @TypeOf(source) {
    comptime inference.requireEffect(@TypeOf(source), "timeout.source");
    const domain = comptime core_resources.scopeDomainFor(@TypeOf(source).Environment);
    return timeoutOn(domain, source, supplied);
}

pub fn uninterruptible(comptime source: anytype) @TypeOf(source) {
    comptime inference.requireEffect(@TypeOf(source), "uninterruptible.source");
    return combinators.uninterruptible(source);
}
