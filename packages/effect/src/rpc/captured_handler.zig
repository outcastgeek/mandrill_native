//! Captured unary handlers retain typed configuration on the existing kernel.
const std = @import("std");
const effects = @import("../core/effect.zig");
const streams = @import("../core/stream.zig");
const outcomes = @import("../core/outcome.zig");
const rt = @import("../runtime/state.zig");
const diagnostics = @import("../runtime/diagnostics.zig");
const storage = @import("../runtime/capture_owner.zig");
const protocol = @import("protocol.zig");
const inference = @import("../dsl/inference.zig");
const ownership = @import("../dsl/ownership.zig");

pub fn Unary(comptime source_operation: anytype, comptime C: type, comptime R: type, comptime callback: anytype) type {
    const Operation = @TypeOf(source_operation);
    protocol.requireDefinition(Operation);
    source_operation.validate();
    if (!@hasDecl(Operation, "Success")) @compileError("captured unary handler requires a unary operation definition");
    const info = inference.info(callback, "makeRpcHandler.handler");
    if (info.param_types.len != 3 and info.param_types.len != 4) @compileError("captured RPC handler requires configuration/request/environment with optional context");
    const contextual = info.param_types.len == 4;
    const ContextInput = if (contextual and info.param_types[1] == *const protocol.Context) *const protocol.Context else protocol.Context;
    const Body = inference.result(callback, if (contextual) &.{ *const C, ContextInput, *const Operation.Request, *const R } else &.{ *const C, *const Operation.Request, *const R }, "makeRpcHandler.handler");
    if (Body != effects.Effect(Operation.Success, Operation.DomainError, R)) @compileError("captured RPC handler must return the definition's exact Effect(Success,Error,R)");
    inline for (.{ Operation.Success, Operation.DomainError }) |T| {
        ownership.validate(T);
        if (ownership.containsOwned(T) and !ownership.declaresOwned(T)) @compileError("captured RPC owning channels require declared ownership before Effect composition");
    }
    const Storage = storage.Owner(C);
    return struct {
        const Self = @This();
        pub const effect_owned_payload = true;
        pub const Descriptor = Operation;
        pub const Environment = R;
        pub const captured_unary_binding = struct {
            pub const definition = source_operation;
            pub const Configuration = C;
            pub const Required = R;
            pub const handler = callback;
        };
        pub const Success = Storage.Held(Operation.Success);
        pub const Error = Storage.Held(Operation.DomainError);
        pub const Result = effects.Effect(Success, Error, R);
        comptime operation: Operation = source_operation,
        capture: Storage,
        pub fn create(allocator: std.mem.Allocator, configuration: C) error{OutOfMemory}!Self {
            return .{ .capture = try Storage.create(allocator, configuration) };
        }
        pub fn clone(self: *const Self) error{OutOfMemory}!Self {
            return self.retain();
        }
        pub fn retain(self: Self) Self {
            return .{ .capture = self.capture.retainClone() };
        }
        pub fn deinit(self: *Self) void {
            self.capture.deinit();
        }
        const Capture = struct {
            pub const effect_owned_payload = true;
            owner: Storage,
            context: protocol.Context,
            request: *const Operation.Request,
            pub fn deinit(self: *@This()) void {
                self.owner.deinit();
            }
        };
        const Frame = struct {
            allocator: std.mem.Allocator,
            parent: *Result.RuntimeAdapter.Job,
            capture: *const Capture,
            child: Body.RuntimeAdapter.Job = undefined,
            outcome: outcomes.Exit(Operation.Success, Operation.DomainError) = undefined,
            fn mapError(owner: Storage, err: Operation.DomainError) Error {
                return owner.keep(err);
            }
            fn complete(_: *rt.State, data: ?*anyopaque) rt.Step {
                const frame: *@This() = @ptrCast(@alignCast(data.?));
                const mapped = outcomes.mapErrorCaptured(Operation.Success, Operation.DomainError, Error, frame.outcome, frame.capture.owner, mapError);
                const result: outcomes.Exit(Success, Error) = switch (mapped) {
                    .success => |value| .{ .success = frame.capture.owner.keep(value) },
                    else => outcomes.castFailure(Success, mapped),
                };
                const parent = frame.parent;
                frame.allocator.destroy(frame);
                return parent.adapterFinish(result);
            }
        };
        fn start(state: *rt.State, parent: *Result.RuntimeAdapter.Job, captured: *const Capture) rt.Step {
            const allocator = effects.resolveWorkAllocator(R, parent.env, state.services) orelse return parent.adapterFinish(.{ .die = outcomes.Defect.out_of_memory(diagnostics.missing_runtime_storage) });
            const frame = allocator.create(Frame) catch return parent.adapterFinish(.{ .die = outcomes.Defect.out_of_memory(diagnostics.allocation_failed) });
            frame.* = .{ .allocator = allocator, .parent = parent, .capture = captured };
            const program = if (contextual)
                callback(captured.owner.borrow(), if (ContextInput == protocol.Context) captured.context else &captured.context, captured.request, parent.env)
            else
                callback(captured.owner.borrow(), captured.request, parent.env);
            frame.child = .{ .program = program, .owned = program.ownership, .env = parent.env, .inherited = state.services, .sink = .{ .output = &frame.outcome, .next_step = .{ .data = frame, .advance = Frame.complete } } };
            return frame.child.adapterStep();
        }
        /// Borrow the request through join; returned owners retain configuration.
        pub fn invoke(self: Self, request: *const Operation.Request) Result {
            return self.invokeWith(protocol.Context.empty, request);
        }
        /// Metadata entries remain caller borrows through join. The context
        /// record itself has stable generated storage for pointer callbacks.
        pub fn invokeWith(self: Self, context: protocol.Context, request: *const Operation.Request) Result {
            const alloc = self.capture.allocator();
            const Node = struct {
                header: rt.DescriptionNode,
                capture: Capture,

                fn destroy(header: *rt.DescriptionNode) void {
                    const node: *@This() = @alignCast(@fieldParentPtr("header", header));
                    node.capture.deinit();
                    header.allocator.destroy(node);
                }

                fn launch(state: *rt.State, parent: *Result.RuntimeAdapter.Job) rt.Step {
                    const node: *const @This() = @ptrCast(@alignCast(parent.program.value.borrowed));
                    return start(state, parent, &node.capture);
                }
            };
            const node = alloc.create(Node) catch {
                return Result.die(outcomes.Defect.out_of_memory(diagnostics.allocation_failed));
            };
            node.* = .{
                .header = .{
                    .previous = null,
                    .allocator = alloc,
                    .destroy = Node.destroy,
                    .origin = .runtime,
                },
                .capture = .{
                    .owner = self.capture.retainClone(),
                    .context = context,
                    .request = request,
                },
            };
            return .{
                .value = .{ .borrowed = @ptrCast(node) },
                .start = Node.launch,
                .ownership = &node.header,
            };
        }
    };
}

pub fn isCanonical(comptime T: type) bool {
    if (@typeInfo(T) != .@"struct" or !@hasDecl(T, "captured_unary_binding")) return false;
    const Shape = T.captured_unary_binding;
    return T == Unary(Shape.definition, Shape.Configuration, Shape.Required, Shape.handler);
}

/// A declaration/configuration pair can be stored directly by the registry;
/// canonical handler admission does not execute its callback or clone data.
pub fn Declared(comptime Entry: type) type {
    return struct {
        const Info = @import("../dsl/declarations.zig").Info(Entry, "RPC runtime binding");
        const definition = Info.definition;
        comptime {
            @import("../dsl/roles.zig").validate(@TypeOf(definition), "RPC runtime binding", &.{ "operation", "handler" }, &.{"environment"});
        }
        const operation = definition.operation;
        const Op = @TypeOf(operation);
        comptime {
            protocol.requireDefinition(Op);
        }
        const stream = @hasDecl(Op, "Chunk");
        const R = @import("../dsl/declaration_environment.zig").environment(definition.handler, definition, if (stream) .{
            .{ .codec = operation.request, .decoding = true }, .{ .codec = operation.chunk, .decoding = false }, .{ .codec = operation.terminal, .decoding = false }, .{ .codec = operation.failure, .decoding = false },
        } else .{
            .{ .codec = operation.request, .decoding = true }, .{ .codec = operation.success, .decoding = false }, .{ .codec = operation.failure, .decoding = false },
        }, "RPC runtime binding.handler", true);
        pub const Prototype = if (stream) @import("captured_stream_handler.zig").Streaming(operation, Info.Inputs, R, definition.handler) else Unary(operation, Info.Inputs, R, definition.handler);
        pub const Program = if (stream) streams.Stream(Op.Event, Op.DomainError, R) else effects.Effect(Op.Success, Op.DomainError, R);
        pub const Configuration = Info.Inputs;
        const callback_info = inference.info(definition.handler, "RPC runtime binding.handler");
        const contextual = callback_info.param_types.len == 4;
        const pointer_context = contextual and callback_info.param_types[1] == *const protocol.Context;
        pub fn launch(entry: *const Entry, context: *const protocol.Context, request: *const Op.Request, env: *const R) Program {
            return launchConfiguration(&entry.inputs, context, request, env);
        }
        pub fn launchConfiguration(configuration: *const Configuration, context: *const protocol.Context, request: *const Op.Request, env: *const R) Program {
            return if (contextual) definition.handler(configuration, if (pointer_context) context else context.*, request, env) else definition.handler(configuration, request, env);
        }
    };
}
