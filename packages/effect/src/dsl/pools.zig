//! Pool factories share one generated input owner and the canonical
//! domain-tagged `primitives/pool.zig` `Pool` backed by `R.memory`.
const std = @import("std");
const effects = @import("../core/effect.zig");
const core_resources = @import("../core/resources.zig");
const pools = @import("../primitives/pool.zig");
const outcomes = @import("../core/outcome.zig");
const rt = @import("../runtime/state.zig");
const diagnostics = @import("../runtime/diagnostics.zig");
const capture_owner = @import("../runtime/capture_owner.zig");
const inference = @import("inference.zig");
const roles = @import("roles.zig");
const ownership = @import("ownership.zig");
const dsl_resources = @import("resources.zig");

fn Factory(comptime T: type, comptime R: type, comptime supplied: anytype) type {
    roles.validate(roles.recordType(supplied), "pool", &.{ "configure", "create", "validate", "dispose" }, &.{});
    ownership.validate(T);
    ownership.requireConcurrent(T, "pool");
    const Create = inference.result(roles.get("create", supplied), &.{ *const T, *const R }, "pool.create");
    inference.requireEffect(Create, "pool.create");
    if (Create.Environment != R) @compileError("pool.create environment mismatch; use an explicit projection");
    const A = Create.Success;
    const E = Create.Error;
    ownership.validate(A);
    if (ownership.containsOwned(A) and !ownership.declaresOwned(A)) @compileError("pool.create owning success requires declared payload ownership before Effect composition; use dsl.ownership.Capture for a generated composite owner");
    if (inference.result(roles.get("configure", supplied), &.{ *const T, *const R }, "pool.configure") != pools.PoolConfig) @compileError("pool.configure requires the canonical primitives.pool.PoolConfig");
    if (inference.result(roles.get("validate", supplied), &.{ *const T, A, *const R }, "pool.validate") != effects.Effect(bool, E, R)) @compileError("pool.validate requires exact Effect(bool,E,R) matching pool.create");
    if (inference.result(roles.get("dispose", supplied), &.{ *const T, A, *const R }, "pool.dispose") != effects.Effect(void, E, R)) @compileError("pool.dispose requires exact Effect(void,E,R) matching pool.create");

    const domain = core_resources.scopeDomainFor(R);
    const PoolType = pools.Pool(A, E, domain);
    const Out = effects.Effect(*PoolType, E, R);
    const Unit = effects.Effect(void, E, R);

    const InputsOwner = capture_owner.Owner(ownership.Capture(T));

    const State = struct {
        pub const effect_owned_payload = true;
        inputs: InputsOwner,
        env: *const R,
        services: rt.Services,
        alloc: std.mem.Allocator,
        pool: ?PoolType = null,

        fn createItem(raw: ?*anyopaque) outcomes.Result(A, E) {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            var state: rt.State = .{ .services = self.services };
            var prog = roles.get("create", supplied)(&self.inputs.borrow().value, self.env);
            defer prog.deinit();
            return switch (prog.runWithState(self.env, &state)) {
                .success => |v| .{ .ok = v },
                .fail => |e| .{ .err = e },
                else => unreachable,
            };
        }

        fn destroyItem(raw: ?*anyopaque, item: *A) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            var state: rt.State = .{ .services = self.services, .protection = 1 };
            var prog = roles.get("dispose", supplied)(&self.inputs.borrow().value, item.*, self.env);
            defer prog.deinit();
            _ = prog.runWithState(self.env, &state);
        }

        fn validateItem(raw: ?*anyopaque, item: *const A) bool {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            var state: rt.State = .{ .services = self.services };
            var prog = roles.get("validate", supplied)(&self.inputs.borrow().value, item.*, self.env);
            defer prog.deinit();
            return switch (prog.runWithState(self.env, &state)) {
                .success => |ok| ok,
                else => false,
            };
        }

        pub fn deinit(self: *@This()) void {
            if (self.pool) |*p| {
                p.shutdown();
                p.deinit(self.alloc);
                self.pool = null;
            }
            self.inputs.deinit();
        }
    };

    const Handle = struct {
        pool_ptr: *PoolType,
        state_ptr: *State,
    };

    return struct {
        pub const OutEffect = Out;

        fn make(env: *const R, scope: anytype, inputs: T) Out {
            const Acquire = effects.Effect(Handle, E, R);
            const svcs = rt.services(R, env);
            const work_alloc = effects.resolveWorkAllocator(R, env, svcs) orelse {
                var abandoned = ownership.Capture(T){ .value = inputs };
                abandoned.deinit();
                return Out.die(outcomes.Defect.init(.invalid_configuration, diagnostics.missing_runtime_storage));
            };

            const InputBox = struct {
                pub const effect_owned_payload = true;
                alloc: std.mem.Allocator,
                inputs: InputsOwner,
                pub fn deinit(self: *@This()) void {
                    self.inputs.deinit();
                }
            };

            const inputs_owner = InputsOwner.create(work_alloc, .{ .value = inputs }) catch {
                return Out.die(outcomes.Defect.out_of_memory(diagnostics.allocation_failed));
            };

            var acquired = dsl_resources.acquire(env, scope, InputBox{ .alloc = work_alloc, .inputs = inputs_owner }, .{
                .acquire = struct {
                    fn start(box: *const InputBox, _: *const R) Acquire {
                        return Acquire.fromBorrowed(InputBox, box, struct {
                            fn run(b: *const InputBox, run_env: *const R) outcomes.Exit(Handle, E) {
                                const run_svcs = rt.services(R, run_env);
                                const io = run_svcs.io orelse return .{
                                    .die = outcomes.Defect.init(.provider_unavailable, diagnostics.provider_unavailable),
                                };
                                const cfg = roles.get("configure", supplied)(&b.inputs.borrow().value, run_env);
                                const st = b.alloc.create(State) catch return .{
                                    .die = outcomes.Defect.out_of_memory(diagnostics.allocation_failed),
                                };
                                st.* = .{
                                    .inputs = b.inputs.retainClone(),
                                    .env = run_env,
                                    .services = run_svcs,
                                    .alloc = b.alloc,
                                };
                                st.pool = PoolType.prepare(b.alloc, io, cfg, .{
                                    .ctx = @ptrCast(st),
                                    .create_fn = State.createItem,
                                    .destroy_fn = State.destroyItem,
                                    .validate_fn = State.validateItem,
                                }) catch |err| {
                                    st.deinit();
                                    b.alloc.destroy(st);
                                    return .{
                                        .die = switch (err) {
                                            error.InvalidConfiguration => outcomes.Defect.init(.invalid_configuration, diagnostics.invalid_configuration),
                                            else => outcomes.Defect.out_of_memory(diagnostics.allocation_failed),
                                        },
                                    };
                                };
                                return .{ .success = .{ .pool_ptr = &st.pool.?, .state_ptr = st } };
                            }
                        }.run);
                    }
                }.start,
                .release = struct {
                    fn release(_: *const InputBox, handle: Handle, _: *const R) Unit {
                        return Unit.fromBorrowed(State, handle.state_ptr, struct {
                            fn run(st: *const State, _: *const R) outcomes.Exit(void, E) {
                                const mutable = @constCast(st);
                                const alloc = mutable.alloc;
                                mutable.deinit();
                                alloc.destroy(mutable);
                                return .{ .success = {} };
                            }
                        }.run);
                    }
                }.release,
            });
            return acquired.mapOwned(env, struct {
                fn unwrap(handle: Handle) *PoolType {
                    return handle.pool_ptr;
                }
            }.unwrap);
        }
    };
}

pub fn make(env: anytype, scope: anytype, inputs: anytype, comptime supplied: anytype) Factory(@TypeOf(inputs), @typeInfo(@TypeOf(env)).pointer.child, supplied).OutEffect {
    return Factory(@TypeOf(inputs), @typeInfo(@TypeOf(env)).pointer.child, supplied).make(env, scope, inputs);
}
