//! Core lazy `Effect(A, E, R)` kernel, zero-alloc static constructors,
//! regional owned runtime constructors, delegating combinator methods, and
//! minimal `EffectBuilder(E, R)` sequencing helper.
//!
//! All runtime allocation flows strictly through sealed `R.memory` (via
//! `rt.Services` and role-typed `FramePool(.work)` / `FramePool(.cleanup)`).
//! Legacy `R.allocator` and ambient allocators are rejected at compile time.

const std = @import("std");
const mem = @import("../memory/memory.zig");
const mem_frame = @import("../memory/frame.zig");
const io_types = @import("../io/types.zig");
const io_dispatch = @import("../io/dispatch.zig");
const rt = @import("../runtime/state.zig");
const trampoline = @import("../runtime/trampoline.zig");
const diagnostics = @import("../runtime/diagnostics.zig");
const native_op = @import("../runtime/native_operation.zig");
const outcomes = @import("outcome.zig");
const cancel = @import("cancellation.zig");
const scope_mod = @import("scope.zig");
const combinators = @import("combinators.zig");
const provision = @import("provision.zig");
const resources = @import("resources.zig");

/// Inspect a comptime callback's Zig 0.17.1 function type info.
pub fn fnInfo(comptime callback: anytype, comptime operation: []const u8) std.lang.Type.Fn {
    const T = @TypeOf(callback);
    const F = switch (@typeInfo(T)) {
        .@"fn" => T,
        .pointer => |p| if (@typeInfo(p.child) == .@"fn")
            p.child
        else
            @compileError(operation ++ " requires a function; got " ++ @typeName(T)),
        else => @compileError(operation ++ " requires a function; got " ++ @typeName(T)),
    };
    const info = @typeInfo(F).@"fn";
    if (info.attrs.varargs) {
        @compileError(operation ++ " does not accept variadic callbacks");
    }
    return info;
}

/// Infer the exact return type of `callback` for the given `Inputs` tuple.
pub fn resultType(
    comptime callback: anytype,
    comptime Inputs: []const type,
    comptime operation: []const u8,
) type {
    const info = fnInfo(callback, operation);
    if (info.param_types.len != Inputs.len) {
        @compileError(operation ++ " callback arity mismatch");
    }
    inline for (info.param_types, Inputs) |actual, required| {
        if (actual != null and actual.? != required) {
            @compileError(operation ++ " callback expected parameter " ++ @typeName(required) ++ "; got " ++ @typeName(actual.?));
        }
    }
    const Args = @Tuple(Inputs);
    return @TypeOf(@call(.auto, callback, @as(Args, undefined)));
}

/// Infer the return type of a unary callback `fn (Input) Out`.
pub fn unaryResult(comptime callback: anytype, comptime Input: type, comptime operation: []const u8) type {
    return resultType(callback, &.{Input}, operation);
}

/// Infer the return type of a continuation accepting `(Input)` or `(Input, *const R)`.
pub fn continuationResult(
    comptime callback: anytype,
    comptime Input: type,
    comptime R: type,
    comptime operation: []const u8,
) type {
    const info = fnInfo(callback, operation);
    return if (info.param_types.len == 2)
        resultType(callback, &.{ Input, *const R }, operation)
    else
        unaryResult(callback, Input, operation);
}

/// Invoke a continuation accepting either `(value)` or `(value, env)`.
pub inline fn callContinuation(
    comptime callback: anytype,
    value: anytype,
    env: anytype,
) continuationResult(callback, @TypeOf(value), @typeInfo(@TypeOf(env)).pointer.child, "continuation") {
    if (comptime fnInfo(callback, "continuation").param_types.len == 2) {
        return callback(value, env);
    }
    return callback(value);
}

/// Return whether `T` is safe to share across concurrent workers based on
/// declared `retained_shape` synchronization contracts.
fn isConcurrentSafeType(comptime T: type) bool {
    if (@typeInfo(T) == .@"struct" and @hasDecl(T, "retained_shape") and @hasDecl(T, "synchronization")) {
        return T.synchronization == .thread_safe;
    }
    return switch (@typeInfo(T)) {
        .@"struct" => |info| blk: {
            inline for (info.field_types, info.field_attrs) |F, attrs| {
                if (!attrs.@"comptime" and !isConcurrentSafeType(F)) break :blk false;
            }
            break :blk true;
        },
        .@"union" => |info| blk: {
            if (info.tag_type == null) break :blk true;
            inline for (info.field_types) |F| {
                if (!isConcurrentSafeType(F)) break :blk false;
            }
            break :blk true;
        },
        .optional => |info| isConcurrentSafeType(info.child),
        .array => |info| isConcurrentSafeType(info.child),
        else => true,
    };
}

/// Exact compile-time check recognizing `Effect(A, E, R)`.
pub fn isEffect(comptime T: type) bool {
    if (@typeInfo(T) != .@"struct") return false;
    if (!@hasDecl(T, "Success") or !@hasDecl(T, "Error") or !@hasDecl(T, "Environment")) return false;
    if (@TypeOf(T.Success) != type or @TypeOf(T.Error) != type or @TypeOf(T.Environment) != type) return false;
    return T == Effect(T.Success, T.Error, T.Environment);
}

/// Compile-time assertion requiring `T` to be an exact `Effect(_, E, R)`.
pub fn requireEffect(
    comptime T: type,
    comptime E: type,
    comptime R: type,
    comptime operation: []const u8,
) void {
    comptime {
        if (!isEffect(T)) {
            @compileError(operation ++ ": " ++ diagnostics.expected_effect ++ "; got " ++ @typeName(T));
        }
        if (T.Error != E) {
            @compileError(operation ++ ": " ++ diagnostics.error_type_mismatch);
        }
        if (T.Environment != R) {
            @compileError(operation ++ ": " ++ diagnostics.environment_mismatch);
        }
    }
}

/// Recast a non-success `Exit(A, E)` into `Exit(B, E)` without losing typed error,
/// defect, interruption, or finalization chains.
pub fn recastFailureExit(comptime B: type, comptime E: type, exit_val: anytype) outcomes.Exit(B, E) {
    return switch (exit_val) {
        .success => unreachable,
        .fail => |e| .{ .fail = e },
        .die => |d| .{ .die = d },
        .interrupted => .interrupted,
        .finalization_failed => |f| .{ .finalization_failed = f },
    };
}

/// Return the currently active logical cancellation token, or `null` inside
/// uninterruptible (`protection > 0`) execution.
pub inline fn activeCancellation(state: *const rt.State) ?*const cancel.Cancellation {
    if (state.protection > 0) return null;
    if (state.branch_cancellation) |tok| return tok;
    if (state.origin_cancellation) |tok| return tok;
    if (!state.ignore_environment_cancellation) return state.services.cancellation;
    return null;
}

/// Report whether environment `R` exposes sealed `memory` or a `FramePool(.work)`.
pub fn hasMemoryCapability(comptime R: type) bool {
    if (R == void or @typeInfo(R) != .@"struct") return false;
    if (@hasField(R, "memory")) return true;
    if (hasWorkFramePool(R)) return true;
    return false;
}

/// Report whether environment `R` exposes a `FramePool(.work)` (via `frames`, `run_frames`, or `work_frames`).
pub fn hasWorkFramePool(comptime R: type) bool {
    if (R == void or @typeInfo(R) != .@"struct") return false;
    if (@hasField(R, "frames") and @FieldType(R, "frames") == mem.RunFrames) return true;
    if (@hasField(R, "run_frames") and @FieldType(R, "run_frames") == mem.RunFrames) return true;
    if (@hasField(R, "work_frames") and @FieldType(R, "work_frames") == mem.FramePool(.work)) return true;
    return false;
}

/// Extract `FramePool(.work)` from `env` when declared on `R`.
pub inline fn workFramePool(comptime R: type, env: *const R) ?mem.FramePool(.work) {
    if (comptime R == void or @typeInfo(R) != .@"struct") return null;
    if (comptime @hasField(R, "frames") and @FieldType(R, "frames") == mem.RunFrames) {
        return env.frames.work;
    }
    if (comptime @hasField(R, "run_frames") and @FieldType(R, "run_frames") == mem.RunFrames) {
        return env.run_frames.work;
    }
    if (comptime @hasField(R, "work_frames") and @FieldType(R, "work_frames") == mem.FramePool(.work)) {
        return env.work_frames;
    }
    return null;
}

/// Report whether environment `R` exposes a `FramePool(.cleanup)` (via `frames`, `run_frames`, or `cleanup_frames`).
pub fn hasCleanupFramePool(comptime R: type) bool {
    if (R == void or @typeInfo(R) != .@"struct") return false;
    if (@hasField(R, "frames") and @FieldType(R, "frames") == mem.RunFrames) return true;
    if (@hasField(R, "run_frames") and @FieldType(R, "run_frames") == mem.RunFrames) return true;
    if (@hasField(R, "cleanup_frames") and @FieldType(R, "cleanup_frames") == mem.FramePool(.cleanup)) return true;
    return false;
}

/// Extract `FramePool(.cleanup)` from `env` when declared on `R`.
pub inline fn cleanupFramePool(comptime R: type, env: *const R) ?mem.FramePool(.cleanup) {
    if (comptime R == void or @typeInfo(R) != .@"struct") return null;
    if (comptime @hasField(R, "frames") and @FieldType(R, "frames") == mem.RunFrames) {
        return env.frames.cleanup;
    }
    if (comptime @hasField(R, "run_frames") and @FieldType(R, "run_frames") == mem.RunFrames) {
        return env.run_frames.cleanup;
    }
    if (comptime @hasField(R, "cleanup_frames") and @FieldType(R, "cleanup_frames") == mem.FramePool(.cleanup)) {
        return env.cleanup_frames;
    }
    return null;
}

/// Enforce at compile time that consumer environment `R` supplies sealed
/// `memory` and an explicit `work_region`.
pub fn requireWorkMemory(comptime R: type, comptime op: []const u8) void {
    comptime {
        if (R == void or @typeInfo(R) != .@"struct" or !hasMemoryCapability(R) or !@hasField(R, "work_region")) {
            @compileError(op ++ " requires consumer environment R to declare sealed `memory` and `work_region: RegionId`");
        }
    }
}

/// Enforce at compile time that consumer environment `R` supplies sealed
/// `memory` and an explicit `cleanup_region`.
pub fn requireCleanupMemory(comptime R: type, comptime op: []const u8) void {
    comptime {
        if (R == void or @typeInfo(R) != .@"struct" or !hasMemoryCapability(R) or !@hasField(R, "cleanup_region")) {
            @compileError(op ++ " requires consumer environment R to declare sealed `memory` and `cleanup_region: RegionId`");
        }
    }
}

/// Resolve the regional work `std.mem.Allocator` strictly from `services` / `R.memory`.
/// Never guesses a region name or falls back to an ambient allocator.
pub fn resolveWorkAllocator(
    comptime R: type,
    env: *const R,
    active_services: rt.Services,
) ?std.mem.Allocator {
    const merged = active_services.inherit(rt.services(R, env));
    return merged.workAllocator();
}

/// Resolve the regional cleanup `std.mem.Allocator` strictly from `services` / `R.memory`.
/// Never guesses a region name, never falls back to `work_region`, and never uses ambient allocators.
pub fn resolveCleanupAllocator(
    comptime R: type,
    env: *const R,
    active_services: rt.Services,
) ?std.mem.Allocator {
    const merged = active_services.inherit(rt.services(R, env));
    return merged.cleanupAllocator();
}

/// Frame storage allocated strictly from `FramePool(.work)` or `R.memory`'s work allocator.
pub fn WorkCell(comptime T: type) type {
    return union(enum) {
        const Self = @This();

        pooled: mem_frame.PinnedCell(T),
        regional: struct {
            ptr: *T,
            allocator: std.mem.Allocator,
        },

        pub fn allocate(
            comptime R: type,
            env: *const R,
            active_services: rt.Services,
            initial: T,
        ) error{ MissingRuntimeStorage, OutOfMemory }!Self {
            if (workFramePool(R, env)) |pool| {
                var reservation = pool.reserve(T) catch return error.OutOfMemory;
                return .{ .pooled = reservation.initialize(initial) };
            }
            const alloc = resolveWorkAllocator(R, env, active_services) orelse return error.MissingRuntimeStorage;
            const allocated = alloc.create(T) catch return error.OutOfMemory;
            allocated.* = initial;
            return .{ .regional = .{ .ptr = allocated, .allocator = alloc } };
        }

        pub fn ptr(self: Self) *T {
            return switch (self) {
                .pooled => |cell| cell.getPtr(),
                .regional => |reg| reg.ptr,
            };
        }

        pub fn deinit(self: *Self) void {
            switch (self.*) {
                .pooled => |*cell| cell.deinit(null),
                .regional => |reg| reg.allocator.destroy(reg.ptr),
            }
            self.* = undefined;
        }
    };
}

fn requireIoEnvironment(comptime R: type, comptime operation: []const u8) void {
    comptime {
        if (R == void or @typeInfo(R) != .@"struct" or !@hasField(R, "io")) {
            @compileError(operation ++ " requires environment R with field 'io' (std.Io or IoTopology)");
        }
        const IoField = @FieldType(R, "io");
        const is_topo = @typeInfo(IoField) == .@"struct" and
            @hasDecl(IoField, "controlIo") and
            @TypeOf(IoField.controlIo) == fn (IoField) std.Io;
        if (IoField != std.Io and !is_topo) {
            @compileError(operation ++ ": " ++ diagnostics.io_field);
        }
    }
}

/// Lazy typed program producing `A`, failing with expected error `E`, and
/// requiring caller-defined environment `R`.
pub fn Effect(comptime A: type, comptime E: type, comptime R: type) type {
    return struct {
        const Self = @This();

        /// Value type carried on the success channel.
        pub const Success = A;
        /// Expected application-failure type carried on the error channel.
        pub const Error = E;
        /// Caller-defined environment type required to execute this Effect.
        pub const Environment = R;

        pub const Sequence = struct {
            items: *const anyopaque,
            len: usize,
            concurrency: ?usize = null,
        };

        pub const Value = union(enum(u8)) {
            none,
            success: A,
            failure: E,
            defect: outcomes.Defect,
            borrowed: *const anyopaque,
            sequence: Sequence,
            duration: std.Io.Duration,
            terminal: outcomes.Exit(A, E),
        };

        pub const Ready = *const fn (*const R, Value, *rt.State) outcomes.Exit(A, E);
        pub const Start = *const fn (*rt.State, *Job) rt.Step;
        pub const Resolve = *const fn (*const R, Value) rt.Services;
        pub const Reduce = *const fn (*const R, Value, *rt.State) Self;
        pub const EntryFunction = *const fn (*const R, Value) outcomes.Exit(A, E);

        value: Value = .none,
        ready: ?Ready = null,
        start: ?Start = null,
        resolve: ?Resolve = null,
        reduce: ?Reduce = null,
        pure_reduce: ?Reduce = null,
        entry: ?EntryFunction = null,
        delivery: rt.Delivery = .ordinary,
        ownership: ?*rt.DescriptionNode = null,

        /// Active trampoline job evaluating one `Effect(A, E, R)` into a `rt.Sink(A, E)`.
        pub const Job = struct {
            program: Self,
            inherited: rt.Services = .{},
            owned: ?*rt.DescriptionNode = null,
            retained: ?*rt.RetainedDescription = null,
            env: *const R,
            sink: rt.Sink(A, E),

            /// Replace the active program with a dynamically produced continuation,
            /// reclaiming any previous job-owned description nodes first.
            pub fn replace(self: *Job, produced: Self) void {
                rt.DescriptionNode.deinit(self.owned);
                self.owned = produced.ownership;
                self.program = produced;
            }

            /// Retain an extra description root for the duration of this job.
            pub fn retainDescription(self: *Job, owner: *rt.DescriptionNode) error{OutOfMemory}!void {
                self.retained = try rt.RetainedDescription.create(owner, self.retained);
            }

            /// Schedule the next non-recursive trampoline step for this job.
            pub fn step(self: *Job) rt.Step {
                return .{
                    .data = @ptrCast(self),
                    .advance = advanceStep,
                };
            }

            /// Release job-owned/retained descriptions and deliver `evaluated` to the sink.
            pub fn finish(self: *Job, evaluated: outcomes.Exit(A, E)) rt.Step {
                rt.DescriptionNode.deinit(self.owned);
                self.owned = null;
                rt.RetainedDescription.deinit(self.retained);
                self.retained = null;
                return self.sink.deliver(evaluated);
            }

            /// Internal adapter hook delivering `evaluated` and reclaiming owned descriptions.
            pub fn adapterFinish(self: *Job, evaluated: outcomes.Exit(A, E)) rt.Step {
                return self.finish(evaluated);
            }

            /// Internal adapter hook scheduling the next step on the trampoline.
            pub fn adapterStep(self: *Job) rt.Step {
                return self.step();
            }

            fn advanceStep(state: *rt.State, raw: ?*anyopaque) rt.Step {
                const self: *Job = @ptrCast(@alignCast(raw.?));
                const resolved = self.program.resolveServices(self.env).inherit(self.inherited);
                state.services = resolved;

                const is_terminal = self.program.delivery == .terminal;
                if (!is_terminal and !state.committed_delivery and state.cancelled()) {
                    return self.finish(.interrupted);
                }

                if (self.program.pure_reduce) |reduce_fn| {
                    const next_prog = reduce_fn(self.env, self.program.value, state);
                    self.replace(next_prog);
                    return self.step();
                }

                if (self.program.reduce) |reduce_fn| {
                    const next_prog = reduce_fn(self.env, self.program.value, state);
                    self.replace(next_prog);
                    return self.step();
                }

                if (self.program.start) |start_fn| {
                    return start_fn(state, self);
                }

                if (self.program.ready) |ready_fn| {
                    var evaluated = ready_fn(self.env, self.program.value, state);
                    state.publish(self.program.delivery);
                    if (!is_terminal and !state.committed_delivery and state.cancelled()) {
                        switch (evaluated) {
                            .success => {
                                evaluated.deinit();
                                return self.finish(.interrupted);
                            },
                            .fail => {
                                if (!(state.fiber and state.protected_failure)) {
                                    evaluated.deinit();
                                    return self.finish(.interrupted);
                                }
                            },
                            else => {},
                        }
                    }
                    return self.finish(evaluated);
                }

                if (self.program.value == .terminal) {
                    state.publish(self.program.delivery);
                    return self.finish(self.program.value.terminal);
                }

                return self.finish(.{ .die = outcomes.Defect.init(.invalid_configuration, diagnostics.invalid_configuration) });
            }
        };

        const AdapterJob = Job;

        /// Internal typed trampoline bridge for codecs and DSL adapters built on this kernel.
        pub const RuntimeAdapter = struct {
            pub const Job = AdapterJob;

            /// Borrow the immediate success value if `program` is a terminal `.success`.
            pub fn terminalSuccess(program: *const Self) ?*const A {
                if (program.ready != terminalReady or program.value != .terminal or program.value.terminal != .success) {
                    return null;
                }
                return &program.value.terminal.success;
            }

            /// Attach a specialized direct entry function for comptime-known programs.
            pub fn specialize(comptime program: Self) Self {
                return withEntry(program);
            }
        };

        fn terminalReady(_: *const R, stored: Value, _: *rt.State) outcomes.Exit(A, E) {
            return stored.terminal;
        }

        fn terminalEntry(_: *const R, stored: Value) outcomes.Exit(A, E) {
            return stored.terminal;
        }

        fn terminalExit(exit_val: outcomes.Exit(A, E)) Self {
            return .{
                .value = .{ .terminal = exit_val },
                .ready = terminalReady,
                .entry = terminalEntry,
                .delivery = .terminal,
            };
        }

        fn withEntry(comptime program: Self) Self {
            var copy = program;
            if (copy.entry == null and copy.ready != null and copy.start == null and copy.reduce == null and copy.pure_reduce == null) {
                copy.entry = struct {
                    fn invoke(env: *const R, stored: Value) outcomes.Exit(A, E) {
                        var local_state: rt.State = .{ .services = rt.services(R, env) };
                        return program.ready.?(env, stored, &local_state);
                    }
                }.invoke;
            }
            return copy;
        }

        /// Report whether all retained description nodes permit worker admission.
        pub fn concurrentSafe(self: *const Self) bool {
            return if (self.ownership) |node| node.concurrent_safe else true;
        }

        /// Release any owned description chain attached to this Effect and invalidate `self`.
        pub fn deinit(self: *Self) void {
            rt.DescriptionNode.deinit(self.ownership);
            self.ownership = null;
            self.* = undefined;
        }

        /// Return a non-owning view of this Effect description (`ownership = null`).
        pub fn borrow(self: Self) Self {
            var view = self;
            view.ownership = null;
            return view;
        }

        /// Resolve runtime services for this Effect given `env`.
        pub fn resolveServices(self: *const Self, env: *const R) rt.Services {
            if (self.resolve) |resolve_fn| {
                return resolve_fn(env, self.value);
            }
            return rt.services(R, env);
        }

        /// Execute this Effect synchronously on the iterative trampoline using `state`.
        /// Does not consume `self`'s ownership chain (caller retains responsibility for `self.deinit()`).
        pub fn runWithState(self: Self, env: *const R, state: *rt.State) outcomes.Exit(A, E) {
            var out: outcomes.Exit(A, E) = undefined;
            var job: Job = .{
                .program = self.borrow(),
                .inherited = state.services,
                .env = env,
                .sink = .{
                    .output = &out,
                    .next_step = rt.Step.done,
                },
            };
            trampoline.drive(job.step(), state);
            return out;
        }

        // ---------------------------------------------------------------------
        // Static zero-allocation constructors
        // ---------------------------------------------------------------------

        /// Lift a pure, non-owning value into a reusable Effect.
        pub fn succeed(value: A) Self {
            if (comptime outcomes.ownsPayload(A)) {
                @compileError(diagnostics.reusable_owned_success);
            }
            var described = terminalExit(.{ .success = value });
            described.delivery = .ordinary;
            return described;
        }

        /// Lift a pure, non-owning expected error `E` into a reusable Effect.
        pub fn fail(err: E) Self {
            if (comptime outcomes.ownsPayload(E)) {
                @compileError(diagnostics.reusable_owned_failure);
            }
            var described = terminalExit(.{ .fail = err });
            described.delivery = .ordinary;
            return described;
        }

        /// Lift an unrecoverable `Defect` onto the die channel.
        pub fn die(defect: outcomes.Defect) Self {
            var described = terminalExit(.{ .die = defect });
            described.delivery = .ordinary;
            return described;
        }

        /// Construct an immediately interrupted Effect.
        pub fn interrupted() Self {
            var described = terminalExit(.interrupted);
            described.delivery = .ordinary;
            return described;
        }

        /// Project a service value from `*const R` when executed.
        pub inline fn service(comptime project: anytype) Self {
            if (comptime unaryResult(project, *const R, "Effect.service") != A) {
                @compileError("Effect.service callback must return " ++ @typeName(A));
            }
            return comptime withEntry(.{
                .ready = struct {
                    fn ready(env: *const R, _: Value, _: *rt.State) outcomes.Exit(A, E) {
                        return .{ .success = project(env) };
                    }
                }.ready,
            });
        }

        /// Evaluate a synchronous computation `fn (*const R) A` when executed.
        pub inline fn sync(comptime callback: anytype) Self {
            if (comptime unaryResult(callback, *const R, "Effect.sync") != A) {
                @compileError("Effect.sync callback must return " ++ @typeName(A));
            }
            return comptime service(callback);
        }

        /// Evaluate a lazy factory `fn (*const R) Exit(A, E)` on each run.
        pub inline fn fromOutcome(comptime factory: anytype) Self {
            if (comptime unaryResult(factory, *const R, "Effect.fromOutcome") != outcomes.Exit(A, E)) {
                @compileError("Effect.fromOutcome callback must return Exit(" ++ @typeName(A) ++ ", " ++ @typeName(E) ++ ")");
            }
            return comptime withEntry(.{
                .ready = struct {
                    fn ready(env: *const R, _: Value, _: *rt.State) outcomes.Exit(A, E) {
                        return factory(env);
                    }
                }.ready,
            });
        }

        /// Lift a pure non-owning `Result(A, E)` into an Effect.
        pub fn fromResult(res: outcomes.Result(A, E)) Self {
            return switch (res) {
                .ok => |v| succeed(v),
                .err => |e| fail(e),
            };
        }

        /// Lift an optional value `?A` into an Effect, failing with `err` when `null`.
        pub fn fromOption(opt: ?A, err: E) Self {
            return if (opt) |v| succeed(v) else fail(err);
        }

        /// Execute a fallible synchronous callback `fn (*const R) Err!A` and map errors via `map_err`.
        pub inline fn trySync(comptime callback: anytype, comptime map_err: anytype) Self {
            const Raw = comptime unaryResult(callback, *const R, "Effect.trySync");
            const eu_info = comptime switch (@typeInfo(Raw)) {
                .error_union => |eu| eu,
                else => @compileError("Effect.trySync callback must return an error union; got " ++ @typeName(Raw)),
            };
            if (comptime eu_info.payload != A) {
                @compileError("Effect.trySync payload must match " ++ @typeName(A));
            }
            if (comptime unaryResult(map_err, eu_info.error_set, "Effect.trySync.map_err") != E) {
                @compileError("Effect.trySync map_err must return " ++ @typeName(E));
            }
            return comptime withEntry(.{
                .ready = struct {
                    fn ready(env: *const R, _: Value, _: *rt.State) outcomes.Exit(A, E) {
                        const val = callback(env) catch |err| {
                            if (@as(anyerror, err) == error.Canceled) return .interrupted;
                            return .{ .fail = map_err(err) };
                        };
                        return .{ .success = val };
                    }
                }.ready,
            });
        }

        /// Execute a fallible I/O callback `fn (*const R) Err!A` requiring `R.io`, mapping errors via `map_err`.
        pub inline fn tryIo(comptime callback: anytype, comptime map_err: anytype) Self {
            comptime requireIoEnvironment(R, "Effect.tryIo");
            return comptime trySync(callback, map_err);
        }

        /// Execute a fallible callback asynchronously on `R.io` via `NativeOperation`,
        /// attaching cooperative cancellation and mapping errors via `map_err`.
        pub inline fn tryNative(comptime callback: anytype, comptime map_err: anytype) Self {
            comptime requireIoEnvironment(R, "Effect.tryNative");
            const Raw = comptime unaryResult(callback, *const R, "Effect.tryNative");
            const eu_info = comptime switch (@typeInfo(Raw)) {
                .error_union => |eu| eu,
                else => @compileError("Effect.tryNative callback must return an error union; got " ++ @typeName(Raw)),
            };
            if (comptime eu_info.payload != A) {
                @compileError("Effect.tryNative payload must match " ++ @typeName(A));
            }
            if (comptime unaryResult(map_err, eu_info.error_set, "Effect.tryNative.map_err") != E) {
                @compileError("Effect.tryNative map_err must return " ++ @typeName(E));
            }
            return comptime .{
                .ready = struct {
                    fn worker(env: *const R) outcomes.Exit(A, E) {
                        const val = callback(env) catch |err| {
                            if (@as(anyerror, err) == error.Canceled) return .interrupted;
                            return .{ .fail = map_err(err) };
                        };
                        return .{ .success = val };
                    }
                    fn ready(env: *const R, _: Value, state: *rt.State) outcomes.Exit(A, E) {
                        const io = state.services.io orelse return .{
                            .die = outcomes.Defect.init(.provider_unavailable, diagnostics.provider_unavailable),
                        };
                        var op = native_op.NativeOperation(A, E).start(io, worker, .{env});
                        defer op.deinit();
                        if (activeCancellation(state)) |tok| {
                            op.attachCancellation(tok);
                        }
                        return op.await();
                    }
                }.ready,
            };
        }

        /// Defer construction of an `Effect(A, E, R)` until execution via `factory(env)`.
        pub inline fn deferEffect(comptime factory: anytype) Self {
            if (comptime unaryResult(factory, *const R, "Effect.deferEffect") != Self) {
                @compileError("Effect.deferEffect factory must return " ++ @typeName(Self));
            }
            return comptime .{
                .reduce = struct {
                    fn reduce(env: *const R, _: Value, _: *rt.State) Self {
                        return factory(env);
                    }
                }.reduce,
            };
        }

        /// Build a lazy Effect borrowing caller-owned state without allocating.
        pub fn fromBorrowed(
            comptime Capture: type,
            capture: *const Capture,
            comptime callback: fn (*const Capture, *const R) outcomes.Exit(A, E),
        ) Self {
            return .{
                .value = .{ .borrowed = @ptrCast(capture) },
                .ready = struct {
                    fn ready(env: *const R, stored: Value, _: *rt.State) outcomes.Exit(A, E) {
                        const borrowed: *const Capture = @ptrCast(@alignCast(stored.borrowed));
                        return callback(borrowed, env);
                    }
                }.ready,
            };
        }

        /// Build a lazy Effect borrowing caller-owned state and receiving the active
        /// logical cancellation token (or `null` when inside uninterruptible protection).
        pub fn fromCancellableBorrowed(
            comptime Capture: type,
            capture: *const Capture,
            comptime callback: fn (*const Capture, *const R, ?*const cancel.Cancellation) outcomes.Exit(A, E),
        ) Self {
            return .{
                .value = .{ .borrowed = @ptrCast(capture) },
                .ready = struct {
                    fn ready(env: *const R, stored: Value, state: *rt.State) outcomes.Exit(A, E) {
                        const borrowed: *const Capture = @ptrCast(@alignCast(stored.borrowed));
                        return callback(borrowed, env, activeCancellation(state));
                    }
                }.ready,
            };
        }

        /// Run a borrowed callback asynchronously on `R.io` via `NativeOperation` with
        /// cooperative cancellation attached.
        pub fn fromNativeBorrowed(
            comptime Capture: type,
            capture: *const Capture,
            comptime callback: fn (*const Capture, *const R) outcomes.Exit(A, E),
        ) Self {
            comptime requireIoEnvironment(R, "Effect.fromNativeBorrowed");
            return .{
                .value = .{ .borrowed = @ptrCast(capture) },
                .ready = struct {
                    fn ready(env: *const R, stored: Value, state: *rt.State) outcomes.Exit(A, E) {
                        const io = state.services.io orelse return .{
                            .die = outcomes.Defect.init(.provider_unavailable, diagnostics.provider_unavailable),
                        };
                        const borrowed: *const Capture = @ptrCast(@alignCast(stored.borrowed));
                        var op = native_op.NativeOperation(A, E).start(io, callback, .{ borrowed, env });
                        defer op.deinit();
                        if (activeCancellation(state)) |tok| {
                            op.attachCancellation(tok);
                        }
                        return op.await();
                    }
                }.ready,
            };
        }

        /// Run a borrowed cancellable callback asynchronously on `R.io` via `NativeOperation`.
        pub fn fromNativeCancellableBorrowed(
            comptime Capture: type,
            capture: *const Capture,
            comptime callback: fn (*const Capture, *const R, ?*const cancel.Cancellation) outcomes.Exit(A, E),
        ) Self {
            comptime requireIoEnvironment(R, "Effect.fromNativeCancellableBorrowed");
            return .{
                .value = .{ .borrowed = @ptrCast(capture) },
                .ready = struct {
                    fn ready(env: *const R, stored: Value, state: *rt.State) outcomes.Exit(A, E) {
                        const io = state.services.io orelse return .{
                            .die = outcomes.Defect.init(.provider_unavailable, diagnostics.provider_unavailable),
                        };
                        const borrowed: *const Capture = @ptrCast(@alignCast(stored.borrowed));
                        const tok = activeCancellation(state);
                        var op = native_op.NativeOperation(A, E).start(io, callback, .{ borrowed, env, tok });
                        defer op.deinit();
                        if (tok) |active_tok| {
                            op.attachCancellation(active_tok);
                        }
                        return op.await();
                    }
                }.ready,
            };
        }

        /// Defer construction of an Effect using borrowed caller state.
        pub fn deferBorrowed(
            comptime Capture: type,
            capture: *const Capture,
            comptime factory: fn (*const Capture, *const R) Self,
        ) Self {
            return .{
                .value = .{ .borrowed = @ptrCast(capture) },
                .reduce = struct {
                    fn reduce(env: *const R, stored: Value, _: *rt.State) Self {
                        const borrowed: *const Capture = @ptrCast(@alignCast(stored.borrowed));
                        return factory(borrowed, env);
                    }
                }.reduce,
            };
        }

        /// Run an asynchronous callback `fn (*const R, ?*const Cancellation) Exit(A, E)`
        /// on `R.io` via `NativeOperation`.
        pub inline fn fromAsync(comptime starter: anytype) Self {
            comptime requireIoEnvironment(R, "Effect.fromAsync");
            const info = comptime fnInfo(starter, "Effect.fromAsync");
            if (comptime info.param_types.len == 1) {
                if (comptime unaryResult(starter, *const R, "Effect.fromAsync") != outcomes.Exit(A, E)) {
                    @compileError("Effect.fromAsync callback must return Exit(" ++ @typeName(A) ++ ", " ++ @typeName(E) ++ ")");
                }
            } else {
                if (comptime resultType(starter, &.{ *const R, ?*const cancel.Cancellation }, "Effect.fromAsync") != outcomes.Exit(A, E)) {
                    @compileError("Effect.fromAsync callback must return Exit(" ++ @typeName(A) ++ ", " ++ @typeName(E) ++ ")");
                }
            }
            return comptime .{
                .ready = struct {
                    fn ready(env: *const R, _: Value, state: *rt.State) outcomes.Exit(A, E) {
                        const io = state.services.io orelse return .{
                            .die = outcomes.Defect.init(.provider_unavailable, diagnostics.provider_unavailable),
                        };
                        const tok = activeCancellation(state);
                        var op = if (comptime info.param_types.len == 1)
                            native_op.NativeOperation(A, E).start(io, starter, .{env})
                        else
                            native_op.NativeOperation(A, E).start(io, starter, .{ env, tok });
                        defer op.deinit();
                        if (tok) |active_tok| {
                            op.attachCancellation(active_tok);
                        }
                        return op.await();
                    }
                }.ready,
            };
        }

        /// Run a borrowed asynchronous callback on `R.io` via `NativeOperation`.
        pub fn fromAsyncBorrowed(
            comptime Capture: type,
            capture: *const Capture,
            comptime starter: fn (*const Capture, *const R, ?*const cancel.Cancellation) outcomes.Exit(A, E),
        ) Self {
            return fromNativeCancellableBorrowed(Capture, capture, starter);
        }

        // ---------------------------------------------------------------------
        // Owned runtime constructors (strictly from R.memory via state.services)
        // ---------------------------------------------------------------------

        /// Move `capture` into a refcounted `DescriptionNode` allocated strictly
        /// from `R.memory`'s work allocator. Rejects legacy `R.allocator`.
        pub fn fromOwned(
            env: *const R,
            capture: anytype,
            comptime callback: fn (*const @TypeOf(capture), *const R) outcomes.Exit(A, E),
        ) Self {
            comptime requireWorkMemory(R, "Effect.fromOwned");
            const Capture = @TypeOf(capture);
            const svcs = rt.services(R, env);
            const alloc = resolveWorkAllocator(R, env, svcs) orelse {
                var abandoned = capture;
                outcomes.discardPayload(&abandoned);
                return die(outcomes.Defect.init(.invalid_configuration, diagnostics.missing_runtime_storage));
            };
            const Node = struct {
                header: rt.DescriptionNode,
                payload: Capture,

                fn destroy(header: *rt.DescriptionNode) void {
                    const node: *@This() = @alignCast(@fieldParentPtr("header", header));
                    outcomes.discardPayload(&node.payload);
                    header.allocator.destroy(node);
                }

                fn ready(run_env: *const R, stored: Value, _: *rt.State) outcomes.Exit(A, E) {
                    const node: *const @This() = @ptrCast(@alignCast(stored.borrowed));
                    return callback(&node.payload, run_env);
                }
            };
            const node = alloc.create(Node) catch {
                var abandoned = capture;
                outcomes.discardPayload(&abandoned);
                return die(outcomes.Defect.out_of_memory(diagnostics.allocation_failed));
            };
            node.* = .{
                .header = .{
                    .previous = null,
                    .allocator = alloc,
                    .destroy = Node.destroy,
                    .origin = .effect,
                    .concurrent_safe = comptime isConcurrentSafeType(Capture),
                },
                .payload = capture,
            };
            return .{
                .value = .{ .borrowed = @ptrCast(node) },
                .ready = Node.ready,
                .ownership = &node.header,
            };
        }

        /// Move `capture` into a refcounted `DescriptionNode` allocated strictly
        /// from `R.memory`'s work allocator, supplying the active cancellation token.
        pub fn fromOwnedCancellable(
            env: *const R,
            capture: anytype,
            comptime callback: fn (*const @TypeOf(capture), *const R, ?*const cancel.Cancellation) outcomes.Exit(A, E),
        ) Self {
            comptime requireWorkMemory(R, "Effect.fromOwnedCancellable");
            const Capture = @TypeOf(capture);
            const svcs = rt.services(R, env);
            const alloc = resolveWorkAllocator(R, env, svcs) orelse {
                var abandoned = capture;
                outcomes.discardPayload(&abandoned);
                return die(outcomes.Defect.init(.invalid_configuration, diagnostics.missing_runtime_storage));
            };
            const Node = struct {
                header: rt.DescriptionNode,
                payload: Capture,

                fn destroy(header: *rt.DescriptionNode) void {
                    const node: *@This() = @alignCast(@fieldParentPtr("header", header));
                    outcomes.discardPayload(&node.payload);
                    header.allocator.destroy(node);
                }

                fn ready(run_env: *const R, stored: Value, state: *rt.State) outcomes.Exit(A, E) {
                    const node: *const @This() = @ptrCast(@alignCast(stored.borrowed));
                    return callback(&node.payload, run_env, activeCancellation(state));
                }
            };
            const node = alloc.create(Node) catch {
                var abandoned = capture;
                outcomes.discardPayload(&abandoned);
                return die(outcomes.Defect.out_of_memory(diagnostics.allocation_failed));
            };
            node.* = .{
                .header = .{
                    .previous = null,
                    .allocator = alloc,
                    .destroy = Node.destroy,
                    .origin = .effect,
                    .concurrent_safe = comptime isConcurrentSafeType(Capture),
                },
                .payload = capture,
            };
            return .{
                .value = .{ .borrowed = @ptrCast(node) },
                .ready = Node.ready,
                .ownership = &node.header,
            };
        }

        /// Move a single-use owning `Exit(A, E)` into a `DescriptionNode` allocated
        /// strictly from `R.memory`'s work allocator. If never executed, `deinit()`
        /// releases the stored `Exit`.
        pub fn fromOwnedOutcome(env: *const R, supplied: outcomes.Exit(A, E)) Self {
            comptime requireWorkMemory(R, "Effect.fromOwnedOutcome");
            const svcs = rt.services(R, env);
            const alloc = resolveWorkAllocator(R, env, svcs) orelse {
                var abandoned = supplied;
                abandoned.deinit();
                return die(outcomes.Defect.init(.invalid_configuration, diagnostics.missing_runtime_storage));
            };
            const Node = struct {
                header: rt.DescriptionNode,
                consumed: std.atomic.Value(bool) = .init(false),
                outcome: outcomes.Exit(A, E),

                fn destroy(header: *rt.DescriptionNode) void {
                    const node: *@This() = @alignCast(@fieldParentPtr("header", header));
                    if (!node.consumed.swap(true, .acq_rel)) {
                        node.outcome.deinit();
                    }
                    header.allocator.destroy(node);
                }

                fn ready(_: *const R, stored: Value, _: *rt.State) outcomes.Exit(A, E) {
                    const node: *@This() = @ptrCast(@alignCast(@constCast(stored.borrowed)));
                    if (node.consumed.swap(true, .acq_rel)) {
                        return .{
                            .die = outcomes.Defect.init(.invalid_configuration, "single-use owned outcome was already consumed"),
                        };
                    }
                    const moved = node.outcome;
                    node.outcome = undefined;
                    return moved;
                }
            };
            const node = alloc.create(Node) catch {
                var abandoned = supplied;
                abandoned.deinit();
                return die(outcomes.Defect.out_of_memory(diagnostics.allocation_failed));
            };
            node.* = .{
                .header = .{
                    .previous = null,
                    .allocator = alloc,
                    .destroy = Node.destroy,
                    .origin = .effect,
                },
                .consumed = .init(false),
                .outcome = supplied,
            };
            return .{
                .value = .{ .borrowed = @ptrCast(node) },
                .ready = Node.ready,
                .ownership = &node.header,
            };
        }

        /// Move an owned success payload into a single-use Effect backed by `R.memory`.
        pub fn fromOwnedSuccess(env: *const R, value: A) Self {
            return fromOwnedOutcome(env, .{ .success = value });
        }

        // ---------------------------------------------------------------------
        // Delegating combinator methods
        // ---------------------------------------------------------------------

        pub fn map(comptime self: Self, comptime f: anytype) Effect(combinators.MapSuccess(Self, f), E, R) {
            return combinators.map(self, f);
        }

        pub fn flatMap(comptime self: Self, comptime f: anytype) combinators.FlatMapResult(Self, f) {
            return combinators.flatMap(self, f);
        }

        pub fn flatMapOwned(
            self: *Self,
            env: *const R,
            comptime B: type,
            comptime f: anytype,
        ) Effect(B, E, R) {
            return combinators.flatMapOwned(self, env, B, f);
        }

        pub fn flatMapCapturedOwned(
            self: *Self,
            env: *const R,
            comptime B: type,
            capture: anytype,
            comptime f: anytype,
        ) Effect(B, E, R) {
            return combinators.flatMapCapturedOwned(self, env, B, capture, f);
        }

        pub fn mapError(comptime self: Self, comptime f: anytype) Effect(A, combinators.MapErrorType(Self, f), R) {
            return combinators.mapError(self, f);
        }

        /// Transform the success value of a runtime-owned Effect, moving `self`
        /// into a `DescriptionNode` backed strictly by `R.memory`'s work allocator.
        pub fn mapOwned(self: *Self, env: *const R, comptime f: anytype) Effect(combinators.MapSuccess(Self, f), E, R) {
            comptime requireWorkMemory(R, "Effect.mapOwned");
            const B = comptime combinators.MapSuccess(Self, f);
            const Out = Effect(B, E, R);
            const info = comptime fnInfo(f, "Effect.mapOwned");
            const svcs = rt.services(R, env);
            const alloc = resolveWorkAllocator(R, env, svcs) orelse {
                self.deinit();
                return Out.die(outcomes.Defect.init(.invalid_configuration, diagnostics.missing_runtime_storage));
            };
            const Node = struct {
                header: rt.DescriptionNode,
                source: Self,

                fn destroy(header: *rt.DescriptionNode) void {
                    const node: *@This() = @alignCast(@fieldParentPtr("header", header));
                    header.allocator.destroy(node);
                }

                fn ready(run_env: *const R, stored: Out.Value, state: *rt.State) outcomes.Exit(B, E) {
                    const node: *const @This() = @ptrCast(@alignCast(stored.borrowed));
                    const src_exit = node.source.runWithState(run_env, state);
                    return switch (src_exit) {
                        .success => |v| .{ .success = if (comptime info.param_types.len == 2) f(v, run_env) else f(v) },
                        else => recastFailureExit(B, E, src_exit),
                    };
                }
            };
            const node = alloc.create(Node) catch {
                self.deinit();
                return Out.die(outcomes.Defect.out_of_memory(diagnostics.allocation_failed));
            };
            node.* = .{
                .header = .{
                    .concurrent_safe = self.concurrentSafe(),
                    .previous = self.ownership,
                    .allocator = alloc,
                    .destroy = Node.destroy,
                    .origin = .effect,
                },
                .source = self.borrow(),
            };
            self.* = undefined;
            return .{
                .value = .{ .borrowed = @ptrCast(node) },
                .ready = Node.ready,
                .ownership = &node.header,
            };
        }

        /// Transform the expected error channel of a runtime-owned Effect, moving
        /// `self` into a `DescriptionNode` backed strictly by `R.memory`'s work allocator.
        pub fn mapErrorOwned(self: *Self, env: *const R, comptime f: anytype) Effect(A, combinators.MapErrorType(Self, f), R) {
            comptime requireWorkMemory(R, "Effect.mapErrorOwned");
            const E2 = comptime combinators.MapErrorType(Self, f);
            const Out = Effect(A, E2, R);
            const info = comptime fnInfo(f, "Effect.mapErrorOwned");
            const svcs = rt.services(R, env);
            const alloc = resolveWorkAllocator(R, env, svcs) orelse {
                self.deinit();
                return Out.die(outcomes.Defect.init(.invalid_configuration, diagnostics.missing_runtime_storage));
            };
            const Node = struct {
                header: rt.DescriptionNode,
                source: Self,

                fn destroy(header: *rt.DescriptionNode) void {
                    const node: *@This() = @alignCast(@fieldParentPtr("header", header));
                    header.allocator.destroy(node);
                }

                fn ready(run_env: *const R, stored: Out.Value, state: *rt.State) outcomes.Exit(A, E2) {
                    const node: *const @This() = @ptrCast(@alignCast(stored.borrowed));
                    const src_exit = node.source.runWithState(run_env, state);
                    if (comptime info.param_types.len == 2) {
                        const wrapped = struct {
                            fn call(ctx: *const R, err: E) E2 {
                                return f(err, ctx);
                            }
                        }.call;
                        return outcomes.mapErrorCaptured(A, E, E2, src_exit, run_env, wrapped);
                    }
                    const wrapped = struct {
                        fn call(err: E) E2 {
                            return f(err);
                        }
                    }.call;
                    return outcomes.mapError(A, E, E2, src_exit, wrapped);
                }
            };
            const node = alloc.create(Node) catch {
                self.deinit();
                return Out.die(outcomes.Defect.out_of_memory(diagnostics.allocation_failed));
            };
            node.* = .{
                .header = .{
                    .concurrent_safe = self.concurrentSafe(),
                    .previous = self.ownership,
                    .allocator = alloc,
                    .destroy = Node.destroy,
                    .origin = .effect,
                },
                .source = self.borrow(),
            };
            self.* = undefined;
            return .{
                .value = .{ .borrowed = @ptrCast(node) },
                .ready = Node.ready,
                .ownership = &node.header,
            };
        }

        pub fn catchAll(comptime self: Self, comptime f: anytype) combinators.CatchAllResult(Self, f) {
            return combinators.catchAll(self, f);
        }

        pub fn either(comptime self: Self) Effect(outcomes.Result(A, E), noreturn, R) {
            return combinators.either(self);
        }

        pub fn option(comptime self: Self) Effect(?A, noreturn, R) {
            return combinators.option(self);
        }

        /// Capture the full terminal `Exit(A, E)` of a runtime-owned Effect onto
        /// the success channel (`Effect(Exit(A, E), void, R)`), backed strictly
        /// by `R.memory`'s work allocator.
        pub fn materializeOwned(self: *Self, env: *const R) Effect(outcomes.Exit(A, E), void, R) {
            const Out = Effect(outcomes.Exit(A, E), void, R);
            const svcs = rt.services(R, env);
            const alloc = resolveWorkAllocator(R, env, svcs) orelse {
                self.deinit();
                return Out.die(outcomes.Defect.init(.invalid_configuration, diagnostics.missing_runtime_storage));
            };
            const Node = struct {
                header: rt.DescriptionNode,
                source: Self,

                fn destroy(header: *rt.DescriptionNode) void {
                    const node: *@This() = @alignCast(@fieldParentPtr("header", header));
                    header.allocator.destroy(node);
                }

                fn ready(run_env: *const R, stored: Out.Value, state: *rt.State) outcomes.Exit(outcomes.Exit(A, E), void) {
                    const node: *const @This() = @ptrCast(@alignCast(stored.borrowed));
                    return .{ .success = node.source.runWithState(run_env, state) };
                }
            };
            const node = alloc.create(Node) catch {
                self.deinit();
                return Out.die(outcomes.Defect.out_of_memory(diagnostics.allocation_failed));
            };
            node.* = .{
                .header = .{
                    .concurrent_safe = self.concurrentSafe(),
                    .previous = self.ownership,
                    .allocator = alloc,
                    .destroy = Node.destroy,
                    .origin = .effect,
                },
                .source = self.borrow(),
            };
            self.* = undefined;
            return .{
                .value = .{ .borrowed = @ptrCast(node) },
                .ready = Node.ready,
                .ownership = &node.header,
            };
        }

        pub fn sandbox(comptime self: Self) Effect(outcomes.Exit(A, E), noreturn, R) {
            return combinators.sandbox(self);
        }

        pub fn zip(comptime self: Self, comptime other: anytype) Effect(@Tuple(&.{ A, @TypeOf(other).Success }), E, R) {
            return combinators.zip(self, other);
        }

        pub fn all(comptime effects_tuple: anytype) Effect(combinators.AllSuccess(@TypeOf(effects_tuple)), E, R) {
            return combinators.all(effects_tuple);
        }

        pub fn forEach(
            comptime Item: type,
            items: []const Item,
            comptime f: anytype,
        ) Effect(outcomes.OwnedSlice(A), E, R) {
            return combinators.forEach(A, E, R, Item, items, f);
        }

        pub fn forEachDiscard(
            comptime Item: type,
            items: []const Item,
            comptime f: anytype,
        ) Effect(void, E, R) {
            return combinators.forEachDiscard(E, R, Item, items, f);
        }

        pub fn retry(comptime self: Self, comptime schedule: anytype) Self {
            return combinators.retry(self, schedule);
        }

        pub fn repeat(comptime self: Self, comptime schedule: anytype) Effect(@TypeOf(schedule).Output, E, R) {
            return combinators.repeat(self, schedule);
        }

        pub fn provide(comptime self: Self, comptime env_value: R) Effect(A, E, void) {
            return provision.provide(self, env_value);
        }

        pub fn provideSome(comptime self: Self, comptime Outer: type, comptime project: anytype) Effect(A, E, Outer) {
            return provision.provideSome(self, Outer, project);
        }

        pub fn acquireRelease(
            comptime self: Self,
            comptime use_fn: anytype,
            comptime release_fn: anytype,
        ) resources.AcquireReleaseResult(Self, use_fn) {
            return resources.acquireRelease(self, use_fn, release_fn);
        }

        pub fn acquireReleaseOwned(
            self: *Self,
            env: *const R,
            comptime use_fn: anytype,
            comptime release_fn: anytype,
        ) resources.AcquireReleaseResult(Self, use_fn) {
            return resources.acquireReleaseOwned(self, env, use_fn, release_fn);
        }

        pub fn scopedCaptured(env: *const R, capture: anytype, comptime body: anytype) Self {
            return resources.scopedCaptured(A, E, R, env, capture, body);
        }

        pub fn scopeAcquire(
            comptime self: Self,
            scope_ptr: anytype,
            comptime release_fn: anytype,
        ) Self {
            return resources.scopeAcquire(self, scope_ptr, release_fn);
        }

        pub fn scoped(comptime body: anytype) Self {
            return resources.scoped(A, E, R, body);
        }

        pub fn uninterruptible(comptime self: Self) Self {
            return combinators.uninterruptible(self);
        }

        pub fn onInterrupt(comptime self: Self, comptime cleanup: anytype) Self {
            return combinators.onInterrupt(self, cleanup);
        }

        fn requireTopologyDispatch(comptime domain: io_types.IoDomainId, comptime required_cap: ?std.meta.FieldEnum(io_types.IoCapabilities), comptime op: []const u8) void {
            comptime {
                if (R == void or @typeInfo(R) != .@"struct" or !@hasField(R, "io")) {
                    @compileError(op ++ " requires environment R with an IoTopology `io` field");
                }
                const IoField = @FieldType(R, "io");
                if (@typeInfo(IoField) != .@"struct" or !@hasDecl(IoField, "domainSpec") or !@hasDecl(IoField, "submit") or !@hasDecl(IoField, "requireCapability")) {
                    @compileError(op ++ " requires R.io to be an IoTopology");
                }
                if (required_cap) |cap| {
                    IoField.requireCapability(domain, cap);
                } else {
                    _ = IoField.domainSpec(domain);
                }
            }
        }

        fn dispatchOn(
            comptime domain: io_types.IoDomainId,
            comptime required_cap: ?std.meta.FieldEnum(io_types.IoCapabilities),
            comptime callback: anytype,
            comptime op: []const u8,
        ) Self {
            comptime requireTopologyDispatch(domain, required_cap, op);
            const info = comptime fnInfo(callback, op);
            comptime {
                if (info.param_types.len == 1) {
                    if (unaryResult(callback, *const R, op) != outcomes.Exit(A, E)) {
                        @compileError(op ++ " callback must return Exit(" ++ @typeName(A) ++ ", " ++ @typeName(E) ++ ")");
                    }
                } else {
                    if (resultType(callback, &.{ *const R, ?*const cancel.Cancellation }, op) != outcomes.Exit(A, E)) {
                        @compileError(op ++ " callback must return Exit(" ++ @typeName(A) ++ ", " ++ @typeName(E) ++ ")");
                    }
                }
            }
            const DispatchCtx = struct {
                env: *const R,
                tok: ?*const cancel.Cancellation,
                exit: outcomes.Exit(A, E) = .interrupted,

                fn execute(raw: *anyopaque) void {
                    const ctx: *@This() = @ptrCast(@alignCast(raw));
                    ctx.exit = if (comptime info.param_types.len == 1)
                        callback(ctx.env)
                    else
                        callback(ctx.env, ctx.tok);
                }
            };
            return .{
                .ready = struct {
                    fn ready(env: *const R, _: Value, state: *rt.State) outcomes.Exit(A, E) {
                        const tok = activeCancellation(state);
                        var ctx: DispatchCtx = .{
                            .env = env,
                            .tok = tok,
                        };
                        const job: io_types.TaskJob = .{
                            .data = @ptrCast(&ctx),
                            .run = DispatchCtx.execute,
                        };
                        var task = (if (comptime required_cap) |cap| switch (cap) {
                            .cpu_parallel => io_dispatch.onCpu(domain, env.io, job),
                            .blocking_safe => io_dispatch.onBlocking(domain, env.io, job),
                            .evented => io_dispatch.onEvented(domain, env.io, job),
                            .control => io_dispatch.onControl(env.io, job),
                            else => io_dispatch.onDomain(domain, env.io, job),
                        } else io_dispatch.onDomain(domain, env.io, job)) catch {
                            return .{ .die = outcomes.Defect.init(.provider_unavailable, diagnostics.provider_unavailable) };
                        };
                        task.await();
                        task.deinit();
                        return ctx.exit;
                    }
                }.ready,
            };
        }

        /// Dispatch `callback` onto the declared `domain` of `R.io`'s `IoTopology`.
        pub inline fn onDomain(comptime domain: io_types.IoDomainId, comptime callback: anytype) Self {
            return dispatchOn(domain, null, callback, "Effect.onDomain");
        }

        /// Dispatch CPU-parallel work onto `domain`, verified at comptime for `cpu_parallel`.
        pub inline fn onCpu(comptime domain: io_types.IoDomainId, comptime callback: anytype) Self {
            return dispatchOn(domain, .cpu_parallel, callback, "Effect.onCpu");
        }

        /// Dispatch blocking-safe work onto `domain`, verified at comptime for `blocking_safe`.
        pub inline fn onBlocking(comptime domain: io_types.IoDomainId, comptime callback: anytype) Self {
            return dispatchOn(domain, .blocking_safe, callback, "Effect.onBlocking");
        }

        /// Dispatch evented work onto `domain`, verified at comptime for `evented`.
        pub inline fn onEvented(comptime domain: io_types.IoDomainId, comptime callback: anytype) Self {
            return dispatchOn(domain, .evented, callback, "Effect.onEvented");
        }

        /// Dispatch work onto `R.io`'s designated `control` domain.
        pub inline fn onControl(comptime callback: anytype) Self {
            comptime {
                if (R == void or @typeInfo(R) != .@"struct" or !@hasField(R, "io")) {
                    @compileError("Effect.onControl requires environment R with an IoTopology `io` field");
                }
                const IoField = @FieldType(R, "io");
                if (@typeInfo(IoField) != .@"struct" or !@hasDecl(IoField, "control_domain")) {
                    @compileError("Effect.onControl requires R.io to be an IoTopology");
                }
                return dispatchOn(IoField.control_domain, .control, callback, "Effect.onControl");
            }
        }

        pub fn fork(
            comptime self: Self,
            comptime domain: io_types.IoDomainId,
            scope: *scope_mod.Scope(E, domain),
        ) Effect(@import("concurrency.zig").Fiber(A, E), E, R) {
            return @import("concurrency.zig").fork(domain, self, scope);
        }

        pub fn race(
            comptime self: Self,
            comptime domain: io_types.IoDomainId,
            comptime other: anytype,
        ) @TypeOf(@import("concurrency.zig").race(domain, self, other)) {
            return @import("concurrency.zig").race(domain, self, other);
        }

        pub fn timeout(
            comptime self: Self,
            comptime domain: io_types.IoDomainId,
            duration: std.Io.Duration,
            comptime on_timeout: anytype,
        ) @TypeOf(@import("concurrency.zig").timeout(domain, duration, on_timeout, self)) {
            return @import("concurrency.zig").timeout(domain, duration, on_timeout, self);
        }

        pub fn allConcurrent(
            comptime domain: io_types.IoDomainId,
            concurrency: usize,
            programs: anytype,
        ) @TypeOf(@import("concurrency.zig").allConcurrent(domain, concurrency, programs)) {
            return @import("concurrency.zig").allConcurrent(domain, concurrency, programs);
        }

        pub fn forEachConcurrent(
            comptime domain: io_types.IoDomainId,
            comptime Item: type,
            concurrency: usize,
            items: []const Item,
            comptime f: anytype,
        ) @TypeOf(@import("concurrency.zig").forEachConcurrent(domain, Item, concurrency, items, f)) {
            return @import("concurrency.zig").forEachConcurrent(domain, Item, concurrency, items, f);
        }
    };
}

/// Minimal comptime-checked sequencing helper over `Effect(_, E, R)` without
/// duplicate verb bloat.
pub fn EffectBuilder(comptime E: type, comptime R: type) type {
    return struct {
        const Unit = Effect(void, E, R);

        /// Lift a non-owning value into `Effect(@TypeOf(value), E, R)`.
        pub fn succeed(value: anytype) Effect(@TypeOf(value), E, R) {
            return Effect(@TypeOf(value), E, R).succeed(value);
        }

        /// Construct an expected typed failure with success type `A`.
        pub fn fail(comptime A: type, err: E) Effect(A, E, R) {
            return Effect(A, E, R).fail(err);
        }

        /// Construct a successful `Effect(void, E, R)`.
        pub fn zero() Unit {
            return Unit.succeed({});
        }

        /// Lift an existing `Effect(_, E, R)` into the builder context.
        pub fn returnFrom(program: anytype) @TypeOf(program) {
            comptime requireEffect(@TypeOf(program), E, R, "EffectBuilder.returnFrom");
            return program;
        }

        /// Defer construction of an `Effect(_, E, R)` until execution.
        pub fn delay(comptime factory: anytype) unaryResult(factory, *const R, "EffectBuilder.delay") {
            const Out = comptime unaryResult(factory, *const R, "EffectBuilder.delay");
            comptime requireEffect(Out, E, R, "EffectBuilder.delay");
            return Out.deferEffect(factory);
        }

        /// Sequence either an `Effect(A, E, R)` or a `ResourceBinding(A, E, R)` into `next`.
        pub fn bind(comptime program: anytype, comptime next: anytype) BindingResult(@TypeOf(program), next) {
            const P = @TypeOf(program);
            if (comptime @typeInfo(P) == .@"struct" and @hasDecl(P, "Resource")) {
                const A = P.Resource;
                const Out = comptime continuationResult(next, resources.ResourceValue(A), R, "EffectBuilder.bind");
                comptime requireEffect(Out, E, R, "EffectBuilder.bind");
                return program.acquire.acquireRelease(struct {
                    fn body(val: A, env: *const R) Out {
                        return callContinuation(next, resources.ResourceValue(A){ .value = val }, env);
                    }
                }.body, struct {
                    fn rel(val: A, primary: outcomes.PrimaryOutcome(E)) Unit {
                        return program.release(val, primary);
                    }
                }.rel);
            }
            comptime requireEffect(P, E, R, "EffectBuilder.bind");
            return program.flatMap(next);
        }

        /// Sequence a `Unit` effect followed by `second`.
        pub fn then(comptime first: Unit, comptime second: anytype) @TypeOf(second) {
            const Second = @TypeOf(second);
            comptime requireEffect(Second, E, R, "EffectBuilder.then");
            return first.flatMap(struct {
                fn next(_: void) Second {
                    return second;
                }
            }.next);
        }

        /// Execute `body` with either a fresh `ResourceBinding` (acquiring and releasing)
        /// or an already-owned `ResourceValue` (borrowing without re-acquiring).
        pub fn using(comptime binding: anytype, comptime body: anytype) BindingResult(@TypeOf(binding), body) {
            const B = @TypeOf(binding);
            if (comptime @typeInfo(B) == .@"struct" and @hasDecl(B, "AlreadyOwnedResource")) {
                const Out = comptime unaryResult(body, B, "EffectBuilder.using");
                comptime requireEffect(Out, E, R, "EffectBuilder.using");
                return body(binding);
            }
            return bind(binding, body);
        }

        fn BindingResult(comptime Binding: type, comptime next: anytype) type {
            if (@typeInfo(Binding) == .@"struct" and @hasDecl(Binding, "AlreadyOwnedResource")) {
                return unaryResult(next, Binding, "EffectBuilder.using");
            }
            if (@typeInfo(Binding) == .@"struct" and @hasDecl(Binding, "Resource")) {
                return continuationResult(next, resources.ResourceValue(Binding.Resource), R, "EffectBuilder.bind");
            }
            return continuationResult(next, Binding.Success, R, "EffectBuilder.bind");
        }
    };
}
