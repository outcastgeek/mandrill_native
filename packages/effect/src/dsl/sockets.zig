//! Managed socket roles lower to `websocket.Connection` cleanup brackets
//! backed strictly by `R.memory` and `core/resources.zig` `CleanupCell`.
const std = @import("std");
const effects = @import("../core/effect.zig");
const sockets = @import("../websocket.zig");
const outcomes = @import("../core/outcome.zig");
const rt = @import("../runtime/state.zig");
const inference = @import("inference.zig");
const roles = @import("roles.zig");
const ownership = @import("ownership.zig");

fn connectFromEnv(
    comptime R: type,
    env: *const R,
    options: sockets.ConnectOptions,
    state: *rt.State,
) outcomes.Exit(sockets.NativeSocket, sockets.Error) {
    const tok = effects.activeCancellation(state);
    if (comptime @hasField(R, "websocket_transport") and @FieldType(R, "websocket_transport") == sockets.Transport) {
        return env.websocket_transport.connect(env.websocket_transport.userdata, options, tok);
    }
    if (comptime @hasField(R, "transport") and @FieldType(R, "transport") == sockets.Transport) {
        return env.transport.connect(env.transport.userdata, options, tok);
    }
    @compileError("withConnection requires environment R with field 'websocket_transport' or 'transport' of type websocket.Transport");
}

fn Factory(comptime T: type, comptime R: type, comptime supplied: anytype, comptime connecting: bool) type {
    roles.validate(roles.recordType(supplied), "socket", if (connecting) &.{ "options", "body" } else &.{ "limits", "acquire", "body" }, &.{"map_error"});
    const Out = inference.result(roles.get("body", supplied), &.{ *const T, *sockets.Connection, *const R }, "socket.body");
    inference.requireEffect(Out, "socket.body");
    if (Out.Environment != R) @compileError("socket.body environment mismatch; use an explicit projection");
    inline for (.{ Out.Success, Out.Error }) |A| {
        ownership.validate(A);
        if (ownership.containsOwned(A) and !ownership.declaresOwned(A)) @compileError("socket.body owning result/error channels require declared payload ownership before composition");
    }
    const has_mapper = roles.has(roles.recordType(supplied), "map_error");
    if (has_mapper) {
        const mapper = roles.get("map_error", supplied);
        const arity = inference.info(mapper, "socket.map_error").param_types.len;
        const Mapped = if (arity == 3) inference.result(mapper, &.{ *const T, sockets.Error, *const R }, "socket.map_error") else inference.continuation(mapper, sockets.Error, R, "socket.map_error");
        if (Mapped != Out.Error) @compileError("socket.map_error must return the body Effect error type");
    } else if (Out.Error != sockets.Error) @compileError("socket requires map_error when the body uses a different error type");
    const Config = if (connecting) sockets.ConnectOptions else sockets.Limits;
    const config_role = if (connecting) "options" else "limits";
    const selected = roles.get(config_role, supplied);
    const static_config = @TypeOf(selected) == Config;
    if (static_config) {
        const limits = if (connecting) selected.limits else selected;
        if (sockets.validate(limits) != .success) @compileError("socket static limits are invalid; supply explicit compatible positive bounds");
    } else if (inference.result(selected, &.{ *const T, *const R }, "socket.configure") != Config) @compileError("socket configuration role must return the existing Limits or ConnectOptions type");
    const Native = effects.Effect(sockets.NativeSocket, sockets.Error, R);
    if (!connecting and inference.result(roles.get("acquire", supplied), &.{ *const T, *const R }, "socket.acquire") != Native) @compileError("socket.acquire requires exact Effect(NativeSocket,WebSocket.Error,R)");

    const Stored = ownership.Capture(T);

    return struct {
        pub const Result = Out;
        fn configure(inputs: *const T, current: *const R) Config {
            return if (comptime static_config) selected else selected(inputs, current);
        }
        fn mapErr(inputs: *const T, err: sockets.Error, current: *const R) Out.Error {
            if (comptime has_mapper) {
                const mapper = roles.get("map_error", supplied);
                if (comptime inference.info(mapper, "socket.map_error").param_types.len == 3) return mapper(inputs, err, current);
                return inference.call(mapper, err, current);
            } else return err;
        }
        fn mapSocketExit(comptime A: type, inputs: *const T, exit_val: outcomes.Exit(A, sockets.Error), current: *const R) outcomes.Exit(A, Out.Error) {
            return switch (exit_val) {
                .success => |v| .{ .success = v },
                .fail => |e| .{ .fail = mapErr(inputs, e, current) },
                .die => |d| .{ .die = d },
                .interrupted => .interrupted,
                .finalization_failed => |f| blk: {
                    const ctx = struct { inputs: *const T, env: *const R }{ .inputs = inputs, .env = current };
                    break :blk outcomes.mapErrorCaptured(A, sockets.Error, Out.Error, .{ .finalization_failed = f }, ctx, struct {
                        fn m(c: @TypeOf(ctx), e: sockets.Error) Out.Error {
                            return mapErr(c.inputs, e, c.env);
                        }
                    }.m);
                },
            };
        }
        fn make(env: *const R, inputs: T) Out {
            return Out.fromOwned(env, Stored{ .value = inputs }, struct {
                fn run(stored: *const Stored, current: *const R) outcomes.Exit(Out.Success, Out.Error) {
                    const svcs = rt.services(R, current);
                    var state: rt.State = .{ .services = svcs };
                    if (state.cancelled()) return .interrupted;
                    const cfg = configure(&stored.value, current);
                    const limits = if (comptime connecting) cfg.limits else cfg;

                    state.protection += 1;
                    if (comptime connecting) {
                        const uri = std.Uri.parse(cfg.uri) catch {
                            state.protection -= 1;
                            return mapSocketExit(Out.Success, &stored.value, .{ .fail = .{ .invalid_options = "invalid WebSocket URI" } }, current);
                        };
                        if (!std.mem.eql(u8, uri.scheme, "ws") and !std.mem.eql(u8, uri.scheme, "wss")) {
                            state.protection -= 1;
                            return mapSocketExit(Out.Success, &stored.value, .{ .fail = .{ .invalid_options = "WebSocket URI scheme must be ws or wss" } }, current);
                        }
                    }
                    const native_exit = if (comptime connecting)
                        connectFromEnv(R, current, cfg, &state)
                    else blk: {
                        var acq_prog = roles.get("acquire", supplied)(&stored.value, current);
                        defer acq_prog.deinit();
                        break :blk acq_prog.runWithState(current, &state);
                    };
                    if (native_exit != .success) {
                        state.protection -= 1;
                        return mapSocketExit(Out.Success, &stored.value, effects.recastFailureExit(Out.Success, sockets.Error, native_exit), current);
                    }

                    const conn_exit = sockets.Connection.acquire(current, native_exit.success, limits);
                    if (conn_exit != .success) {
                        var sock = native_exit.success;
                        _ = sock.vtable.dispose(sock.userdata);
                        state.protection -= 1;
                        return mapSocketExit(Out.Success, &stored.value, effects.recastFailureExit(Out.Success, sockets.Error, conn_exit), current);
                    }
                    state.protection -= 1;

                    const conn = conn_exit.success;
                    const body_exit: outcomes.Exit(Out.Success, Out.Error) = if (state.cancelled())
                        .interrupted
                    else blk: {
                        var body_prog = roles.get("body", supplied)(&stored.value, conn, current);
                        defer body_prog.deinit();
                        break :blk body_prog.runWithState(current, &state);
                    };

                    state.protection += 1;
                    const close_exit = conn.close();
                    const abort_exit: outcomes.Exit(void, sockets.Error) = if (close_exit != .success and body_exit != .fail) conn.abort() else .{ .success = {} };
                    const dispose_exit = conn.dispose();
                    state.protection -= 1;

                    if (close_exit == .success and abort_exit == .success and dispose_exit == .success) return body_exit;
                    const cleanup_alloc = effects.resolveCleanupAllocator(R, current, svcs);
                    var storage = outcomes.CleanupStorage(Out.Error).init(cleanup_alloc);
                    if (close_exit != .success) {
                        var mapped_close = mapSocketExit(void, &stored.value, close_exit, current);
                        storage.appendExit(void, &mapped_close);
                    }
                    if (abort_exit != .success) {
                        var mapped_abort = mapSocketExit(void, &stored.value, abort_exit, current);
                        storage.appendExit(void, &mapped_abort);
                    }
                    if (dispose_exit != .success) {
                        var mapped_dispose = mapSocketExit(void, &stored.value, dispose_exit, current);
                        storage.appendExit(void, &mapped_dispose);
                    }
                    if (storage.isEmpty()) return body_exit;
                    var body = body_exit;
                    return switch (body) {
                        .success => |*v| blk: {
                            outcomes.discardPayload(v);
                            break :blk .{ .finalization_failed = storage.intoFinalization(.succeeded) };
                        },
                        .fail => |e| .{ .finalization_failed = storage.intoFinalization(.{ .failed = e }) },
                        .die => |d| .{ .finalization_failed = storage.intoFinalization(.{ .defected = d }) },
                        .interrupted => .{ .finalization_failed = storage.intoFinalization(.was_interrupted) },
                        .finalization_failed => body,
                    };
                }
            }.run);
        }
    };
}

pub fn withSocket(env: anytype, inputs: anytype, comptime supplied: anytype) Factory(@TypeOf(inputs), @typeInfo(@TypeOf(env)).pointer.child, supplied, false).Result {
    return Factory(@TypeOf(inputs), @typeInfo(@TypeOf(env)).pointer.child, supplied, false).make(env, inputs);
}
pub fn withConnection(env: anytype, inputs: anytype, comptime supplied: anytype) Factory(@TypeOf(inputs), @typeInfo(@TypeOf(env)).pointer.child, supplied, true).Result {
    return Factory(@TypeOf(inputs), @typeInfo(@TypeOf(env)).pointer.child, supplied, true).make(env, inputs);
}
