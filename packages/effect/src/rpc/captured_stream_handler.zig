//! Runtime stream configuration is retained by the existing reader scope.
const std = @import("std");
const effects = @import("../core/effect.zig");
const streams = @import("../core/stream.zig");
const outcomes = @import("../core/outcome.zig");
const scopes = @import("../core/scope.zig");
const resources_core = @import("../core/resources.zig");
const rt = @import("../runtime/state.zig");
const diagnostics = @import("../runtime/diagnostics.zig");
const storage = @import("../runtime/capture_owner.zig");
const protocol = @import("protocol.zig");
const inference = @import("../dsl/inference.zig");
const ownership = @import("../dsl/ownership.zig");

pub fn Streaming(comptime definition: anytype, comptime C: type, comptime R: type, comptime callback: anytype) type {
    const Op = @TypeOf(definition);
    protocol.requireDefinition(Op);
    definition.validate();
    if (!@hasDecl(Op, "Chunk") or !@hasDecl(Op, "Terminal")) @compileError("captured streaming handler requires a streaming operation definition");
    const info = inference.info(callback, "makeRpcHandler.handler");
    if (info.param_types.len != 3 and info.param_types.len != 4) @compileError("captured RPC streaming handler requires configuration/request/environment with optional context");
    const contextual = info.param_types.len == 4;
    const ContextInput = if (contextual and info.param_types[1] == *const protocol.Context) *const protocol.Context else protocol.Context;
    const Stream = streams.Stream(Op.Event, Op.DomainError, R);
    const Returned = inference.result(callback, if (contextual) &.{ *const C, ContextInput, *const Op.Request, *const R } else &.{ *const C, *const Op.Request, *const R }, "makeRpcHandler.handler");
    if (Returned != Stream) @compileError("captured RPC streaming handler must return the definition's exact Stream(Event,Error,R)");
    inline for (.{ Op.Event, Op.DomainError }) |T| {
        ownership.validate(T);
        if (ownership.containsOwned(T) and !ownership.declaresOwned(T)) @compileError("captured RPC owning channels require declared ownership before Stream composition");
    }
    const Storage = storage.Owner(C);
    return struct {
        const Self = @This();
        pub const effect_owned_payload = true;
        pub const Descriptor = Op;
        pub const Environment = R;
        pub const Error = Op.DomainError;
        pub const Reader = streams.StreamReader(Op.Event, Error, R);
        pub const Open = effects.Effect(Reader, Error, R);
        pub const captured_stream_binding = struct {
            pub const Operation = definition;
            pub const Configuration = C;
            pub const Required = R;
            pub const Handler = callback;
        };
        comptime operation: Op = definition,
        capture: Storage,
        pub fn create(allocator: std.mem.Allocator, configuration: C) error{OutOfMemory}!Self {
            return .{ .capture = try Storage.create(allocator, configuration) };
        }
        pub fn retain(self: Self) Self {
            return .{ .capture = self.capture.retainClone() };
        }
        pub fn clone(self: *const Self) error{OutOfMemory}!Self {
            return self.retain();
        }
        pub fn deinit(self: *Self) void {
            self.capture.deinit();
        }
        const Call = struct {
            pub const effect_owned_payload = true;
            configuration: Storage,
            context: protocol.Context,
            request: *const Op.Request,
            scope: *resources_core.ScopeFor(Error, R),
            pub fn deinit(self: *@This()) void {
                self.configuration.deinit();
            }
        };
        const CallOwner = storage.Owner(Call);
        const Unit = effects.Effect(void, Error, R);
        fn admitted(_: *const CallOwner, _: *const R) Unit {
            return Unit.succeed({});
        }
        fn released(_: *const CallOwner, _: void, _: *const R) Unit {
            return Unit.succeed({});
        }
        const RetainedReaderState = struct {
            allocator: std.mem.Allocator,
            inner: Reader,
            owner: CallOwner,

            fn pull(raw: ?*anyopaque, env: *const R, active: *rt.State) outcomes.Exit(streams.Chunk(Op.Event), Error) {
                const s: *@This() = @ptrCast(@alignCast(raw.?));
                return s.inner.pullDirect(env, active);
            }

            fn deinit(raw: ?*anyopaque) void {
                const s: *@This() = @ptrCast(@alignCast(raw.?));
                const alloc = s.allocator;
                s.inner.deinit();
                s.owner.deinit();
                alloc.destroy(s);
            }
        };

        /// Request and context entries are native borrows through reader scope
        /// close. The context record and configuration have generated storage.
        /// Opening must execute before closing its supplied existing Scope(E).
        pub fn openWith(self: Self, scope: *resources_core.ScopeFor(Error, R), context: protocol.Context, request: *const Op.Request) Open {
            const allocator = self.capture.allocator();
            var call = CallOwner.create(allocator, .{ .configuration = self.capture.retainClone(), .context = context, .request = request, .scope = scope }) catch return Open.die(outcomes.Defect.out_of_memory(diagnostics.allocation_failed));
            const Node = struct {
                header: rt.DescriptionNode,
                stored: CallOwner,

                fn destroy(header: *rt.DescriptionNode) void {
                    const node: *@This() = @alignCast(@fieldParentPtr("header", header));
                    node.stored.deinit();
                    header.allocator.destroy(node);
                }

                fn ready(current: *const R, val: Open.Value, active: *rt.State) outcomes.Exit(Reader, Error) {
                    const node: *const @This() = @ptrCast(@alignCast(val.borrowed));
                    const call_ptr = node.stored.borrow();
                    const Guard = struct {
                        allocator: std.mem.Allocator,

                        fn run(raw: *anyopaque) outcomes.Exit(void, Error) {
                            const g: *@This() = @ptrCast(@alignCast(raw));
                            g.allocator.destroy(g);
                            return .{ .success = {} };
                        }
                    };
                    const guard = node.stored.allocator().create(Guard) catch
                        return .{ .die = outcomes.Defect.out_of_memory(diagnostics.allocation_failed) };
                    guard.* = .{ .allocator = node.stored.allocator() };
                    call_ptr.scope.register(.{
                        .data = @ptrCast(guard),
                        .run = Guard.run,
                    }) catch |reg_err| {
                        node.stored.allocator().destroy(guard);
                        return switch (reg_err) {
                            error.ScopeClosing => .interrupted,
                            error.ScopeClosed => .{ .die = outcomes.Defect.init(.invalid_configuration, "scope already closed") },
                            error.CapacityExceeded, error.OutOfMemory => .{ .die = outcomes.Defect.cleanup_overflow(diagnostics.cleanup_overflow) },
                        };
                    };
                    const stream = if (contextual)
                        callback(call_ptr.configuration.borrow(), if (ContextInput == protocol.Context) call_ptr.context else &call_ptr.context, call_ptr.request, current)
                    else
                        callback(call_ptr.configuration.borrow(), call_ptr.request, current);
                    var opening = stream.open();
                    defer opening.deinit();
                    const opened = opening.runWithState(current, active);
                    const inner_reader = switch (opened) {
                        .success => |r| r,
                        else => return opened,
                    };
                    const retained_state = node.stored.allocator().create(RetainedReaderState) catch {
                        var dropped = inner_reader;
                        dropped.deinit();
                        return .{ .die = outcomes.Defect.out_of_memory(diagnostics.allocation_failed) };
                    };
                    retained_state.* = .{
                        .allocator = node.stored.allocator(),
                        .inner = inner_reader,
                        .owner = node.stored.retainClone(),
                    };
                    return .{ .success = .{
                        .data = @ptrCast(retained_state),
                        .pull_fn = RetainedReaderState.pull,
                        .deinit_fn = RetainedReaderState.deinit,
                        .clone_fn = null,
                    } };
                }
            };
            const node = allocator.create(Node) catch {
                call.deinit();
                return Open.die(outcomes.Defect.out_of_memory(diagnostics.allocation_failed));
            };
            node.* = .{
                .header = .{
                    .previous = null,
                    .allocator = allocator,
                    .destroy = Node.destroy,
                    .origin = .runtime,
                },
                .stored = call,
            };
            return .{
                .value = .{ .borrowed = @ptrCast(node) },
                .ready = Node.ready,
                .ownership = &node.header,
            };
        }
        pub fn open(self: Self, scope: *resources_core.ScopeFor(Error, R), request: *const Op.Request) Open {
            return self.openWith(scope, protocol.Context.empty, request);
        }
    };
}

pub fn isCanonical(comptime T: type) bool {
    if (@typeInfo(T) != .@"struct" or !@hasDecl(T, "captured_stream_binding")) return false;
    const D = T.captured_stream_binding;
    return T == Streaming(D.Operation, D.Configuration, D.Required, D.Handler);
}
