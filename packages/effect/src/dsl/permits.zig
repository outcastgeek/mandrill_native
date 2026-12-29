//! Permit syntax infers body channels and retains explicit admission mapping.
//! All semaphores are domain-tagged (`IoDomainId`) and pre-allocated explicitly
//! with zero runtime heap allocation.
const std = @import("std");
const gates = @import("../primitives/semaphore.zig");
const io_types = @import("../io/types.zig");
const effects = @import("../core/effect.zig");
const outcomes = @import("../core/outcome.zig");
const rt = @import("../runtime/state.zig");
const inference = @import("inference.zig");
const roles = @import("roles.zig");
const ownership = @import("ownership.zig");

pub fn eqlBytes(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn validate(comptime domain: io_types.IoDomainId, comptime R: type, comptime Out: type, comptime supplied: anytype) void {
    roles.validate(roles.recordType(supplied), "withPermit", &.{ "select", "map_error", "body" }, &.{"key"});
    inference.requireEffect(Out, "withPermit.body");
    if (Out.Environment != R) @compileError("withPermit.body environment mismatch; use an explicit projection");
    const Gate = inference.unary(roles.get("select", supplied), *const R, "withPermit.select");
    const Sem = gates.Semaphore(domain);
    const PartSem = gates.PartitionedSemaphore([]const u8, domain, eqlBytes);
    if (Gate != *Sem and Gate != *PartSem and Gate != *const Sem and Gate != *const PartSem)
        @compileError("withPermit.select must select a domain-matching Semaphore or PartitionedSemaphore");
    const partitioned = (Gate == *PartSem or Gate == *const PartSem);
    if (partitioned != roles.has(roles.recordType(supplied), "key")) @compileError("withPermit.key is required exactly for a PartitionedSemaphore");
    if (partitioned and inference.unary(roles.get("key", supplied), *const R, "withPermit.key") != []const u8) @compileError("withPermit.key requires a borrowed []const u8");
    if (inference.unary(roles.get("map_error", supplied), gates.AcquireError, "withPermit.map_error") != Out.Error) @compileError("withPermit.map_error must return the exact body E");
}

fn bodyType(comptime domain: io_types.IoDomainId, comptime supplied: anytype) type {
    roles.validate(roles.recordType(supplied), "withPermit", &.{ "select", "map_error", "body" }, &.{"key"});
    const R = inference.environment(roles.get("body", supplied), "withPermit.body");
    const Out = inference.unary(roles.get("body", supplied), *const R, "withPermit.body");
    validate(domain, R, Out, supplied);
    return Out;
}

fn runWithPermit(
    comptime Out: type,
    comptime R: type,
    comptime supplied: anytype,
    env: *const R,
    state: *rt.State,
    comptime body_fn: anytype,
    body_ctx: anytype,
) outcomes.Exit(Out.Success, Out.Error) {
    const select = roles.get("select", supplied);
    const map_error = roles.get("map_error", supplied);
    const gate = select(env);
    const tok_const = effects.activeCancellation(state);
    const tok = if (tok_const) |t| @constCast(t) else null;

    if (comptime roles.has(roles.recordType(supplied), "key")) {
        const key = roles.get("key", supplied)(env);
        gate.acquire(key, 1, tok) catch |err| {
            return switch (err) {
                error.Interrupted => .interrupted,
                else => .{ .fail = map_error(err) },
            };
        };
        defer gate.release(key, 1) catch {};
        var prog = body_fn(body_ctx, env);
        defer prog.deinit();
        return prog.runWithState(env, state);
    } else {
        gate.acquire(1, tok) catch |err| {
            return switch (err) {
                error.Interrupted => .interrupted,
                else => .{ .fail = map_error(err) },
            };
        };
        defer gate.release(1) catch {};
        var prog = body_fn(body_ctx, env);
        defer prog.deinit();
        return prog.runWithState(env, state);
    }
}

pub fn with(comptime domain: io_types.IoDomainId, comptime supplied: anytype) bodyType(domain, supplied) {
    const Out = bodyType(domain, supplied);
    const R = Out.Environment;
    return .{
        .ready = struct {
            fn ready(env: *const R, _: Out.Value, state: *rt.State) outcomes.Exit(Out.Success, Out.Error) {
                const invoke = struct {
                    fn call(_: void, current: *const R) Out {
                        return roles.get("body", supplied)(current);
                    }
                }.call;
                return runWithPermit(Out, R, supplied, env, state, invoke, {});
            }
        }.ready,
    };
}

fn capturedType(comptime domain: io_types.IoDomainId, comptime T: type, comptime R: type, comptime supplied: anytype) type {
    roles.validate(roles.recordType(supplied), "withPermitCaptured", &.{ "select", "map_error", "body" }, &.{"key"});
    const Out = inference.result(roles.get("body", supplied), &.{ *const T, *const R }, "withPermitCaptured.body");
    validate(domain, R, Out, supplied);
    return Out;
}

pub fn captured(comptime domain: io_types.IoDomainId, env: anytype, capture: anytype, comptime supplied: anytype) capturedType(domain, @TypeOf(capture), @typeInfo(@TypeOf(env)).pointer.child, supplied) {
    const T = @TypeOf(capture);
    const R = @typeInfo(@TypeOf(env)).pointer.child;
    const Out = capturedType(domain, T, R, supplied);
    const Stored = ownership.Capture(T);
    const diagnostics = @import("../runtime/diagnostics.zig");
    const svcs = rt.services(R, env);
    const alloc = effects.resolveWorkAllocator(R, env, svcs) orelse {
        var abandoned = Stored{ .value = capture };
        abandoned.deinit();
        return Out.die(outcomes.Defect.init(.invalid_configuration, diagnostics.missing_runtime_storage));
    };
    const Node = struct {
        header: rt.DescriptionNode,
        payload: Stored,

        fn destroy(header: *rt.DescriptionNode) void {
            const node: *@This() = @alignCast(@fieldParentPtr("header", header));
            node.payload.deinit();
            header.allocator.destroy(node);
        }

        fn ready(current: *const R, stored: Out.Value, state: *rt.State) outcomes.Exit(Out.Success, Out.Error) {
            const node: *const @This() = @ptrCast(@alignCast(stored.borrowed));
            const call_body = struct {
                fn call(ptr: *const Stored, run_env: *const R) Out {
                    return roles.get("body", supplied)(&ptr.value, run_env);
                }
            }.call;
            return runWithPermit(Out, R, supplied, current, state, call_body, &node.payload);
        }
    };
    const node = alloc.create(Node) catch {
        var abandoned = Stored{ .value = capture };
        abandoned.deinit();
        return Out.die(outcomes.Defect.out_of_memory(diagnostics.allocation_failed));
    };
    node.* = .{
        .header = .{
            .previous = null,
            .allocator = alloc,
            .destroy = Node.destroy,
            .origin = .effect,
        },
        .payload = .{ .value = capture },
    };
    return .{
        .value = .{ .borrowed = @ptrCast(node) },
        .ready = Node.ready,
        .ownership = &node.header,
    };
}

pub fn semaphore(
    comptime domain: io_types.IoDomainId,
    alloc: std.mem.Allocator,
    io: std.Io,
    capacity: usize,
    max_waiters: usize,
) @TypeOf(gates.Semaphore(domain).prepare(alloc, io, capacity, max_waiters)) {
    return gates.Semaphore(domain).prepare(alloc, io, capacity, max_waiters);
}

pub fn semaphoreStatic(
    comptime domain: io_types.IoDomainId,
    alloc: std.mem.Allocator,
    io: std.Io,
    comptime capacity: usize,
    comptime max_waiters: usize,
) @TypeOf(gates.Semaphore(domain).prepare(alloc, io, capacity, max_waiters)) {
    if (capacity == 0) @compileError("semaphore capacity must be positive");
    return gates.Semaphore(domain).prepare(alloc, io, capacity, max_waiters);
}

pub fn partitions(
    comptime domain: io_types.IoDomainId,
    alloc: std.mem.Allocator,
    io: std.Io,
    maximum: usize,
    permits_per_partition: usize,
    max_waiters_per_key: usize,
) @TypeOf(gates.PartitionedSemaphore([]const u8, domain, eqlBytes).prepare(alloc, io, maximum, permits_per_partition, max_waiters_per_key)) {
    return gates.PartitionedSemaphore([]const u8, domain, eqlBytes).prepare(alloc, io, maximum, permits_per_partition, max_waiters_per_key);
}

pub fn partitionsStatic(
    comptime domain: io_types.IoDomainId,
    alloc: std.mem.Allocator,
    io: std.Io,
    comptime maximum: usize,
    comptime permits_per_partition: usize,
    comptime max_waiters_per_key: usize,
) @TypeOf(gates.PartitionedSemaphore([]const u8, domain, eqlBytes).prepare(alloc, io, maximum, permits_per_partition, max_waiters_per_key)) {
    if (maximum == 0 or permits_per_partition == 0) @compileError("partitioned semaphore bounds must be positive");
    return gates.PartitionedSemaphore([]const u8, domain, eqlBytes).prepare(alloc, io, maximum, permits_per_partition, max_waiters_per_key);
}
