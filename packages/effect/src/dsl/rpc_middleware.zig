//! Inferred runtime middleware declarations lower to the existing RPC owner,
//! backed strictly by `R.memory`.
const effects = @import("../core/effect.zig");
const outcomes = @import("../core/outcome.zig");
const scopes = @import("../core/scope.zig");
const core_resources = @import("../core/resources.zig");
const runtime = @import("../runtime/state.zig");
const diagnostics = @import("../runtime/diagnostics.zig");
const middleware = @import("../rpc/middleware.zig");
const declarations = @import("declarations.zig");
const roles = @import("roles.zig");
const inference = @import("inference.zig");
const ownership = @import("ownership.zig");

fn Environment(comptime P: type) type {
    if (@typeInfo(P) != .pointer or @typeInfo(P).pointer.size != .one) @compileError("withRpcMiddleware requires a borrowed environment pointer");
    return @typeInfo(P).pointer.child;
}
fn requireChannel(comptime T: type) void {
    if (ownership.containsOwned(T) and !ownership.declaresOwned(T)) @compileError("RPC middleware owning channels require declared ownership before Effect composition");
}
fn Declaration(comptime P: type, comptime Carrier: type) type {
    return struct {
        const R = Environment(P);
        const Info = declarations.Info(Carrier, "withRpcMiddleware");
        const supplied = Info.definition;
        comptime {
            roles.validate(roles.recordType(supplied), "withRpcMiddleware", &.{ "acquire", "project", "use" }, &.{"release"});
        }
        const C = Info.Inputs;
        const Stored = ownership.Capture(C);
        const acquire = roles.get("acquire", supplied);
        const project = roles.get("project", supplied);
        const use = roles.get("use", supplied);
        const Acquire = inference.result(acquire, &.{ *const C, *const R }, "withRpcMiddleware.acquire");
        comptime {
            inference.requireEffect(Acquire, "withRpcMiddleware.acquire");
            if (Acquire.Environment != R) @compileError("withRpcMiddleware.acquire environment mismatch; use an explicit projection");
            requireChannel(Acquire.Success);
            requireChannel(Acquire.Error);
        }
        const Service = Acquire.Success;
        const M = Acquire.Error;
        const Projected = inference.result(project, &.{ *const C, *const Service, *const R }, "withRpcMiddleware.project");
        const effect_projection = @typeInfo(Projected) == .@"struct" and @hasDecl(Projected, "Success") and @hasDecl(Projected, "Error") and @hasDecl(Projected, "Environment");
        const HandlerEnv = if (effect_projection) Projected.Success else if (@typeInfo(Projected) == .@"union" and @hasField(Projected, "ok") and @hasField(Projected, "err")) @FieldType(Projected, "ok") else Projected;
        comptime {
            if (Projected != HandlerEnv and Projected != outcomes.Result(HandlerEnv, M) and Projected != effects.Effect(HandlerEnv, M, R)) @compileError("withRpcMiddleware.project requires a handler environment, exact Result(HandlerEnv,MiddlewareError), or exact Effect(HandlerEnv,MiddlewareError,R)");
            requireChannel(HandlerEnv);
        }
        const Body = inference.result(use, &.{ *const C, *const HandlerEnv }, "withRpcMiddleware.use");
        comptime {
            inference.requireEffect(Body, "withRpcMiddleware.use");
            if (Body.Environment != HandlerEnv) @compileError("withRpcMiddleware.use must require the projected handler environment");
            requireChannel(Body.Success);
            requireChannel(Body.Error);
        }
        const Result = effects.Effect(Body.Success, middleware.Failure(Body.Error, M), R);
        const Cleanup = effects.Effect(void, M, R);
        comptime {
            if (roles.has(roles.recordType(supplied), "release") and inference.result(roles.get("release", supplied), &.{ *const C, *const Service, *const outcomes.PrimaryOutcome(Result.Error), *const R }, "withRpcMiddleware.release") != Cleanup) @compileError("withRpcMiddleware.release requires exact Effect(void,MiddlewareError,R)");
        }
        fn cleanup(stored: *const Stored, service: *const Service, primary: *const outcomes.PrimaryOutcome(Result.Error), current: *const R) Cleanup {
            return roles.get("release", supplied)(&stored.value, service, primary, current);
        }
        fn connect(stored: *const Stored, service: *const Service, current: *const R) Projected {
            return project(&stored.value, service, current);
        }
        fn handle(stored: *const Stored, current: *const HandlerEnv) Body {
            return use(&stored.value, current);
        }
        fn run(stored: *const Stored, _: void, current: *const R) Result {
            var managed: middleware.Middleware(Service, M, R) = .{ .acquire = acquire(&stored.value, current) };
            if (comptime roles.has(roles.recordType(supplied), "release")) return managed.applyManagedTo(Stored, Body.Success, Body.Error, HandlerEnv, connect, handle, cleanup, stored, current);
            return managed.applyOwnedTo(Stored, Body.Success, Body.Error, HandlerEnv, connect, handle, stored, current);
        }
    };
}

/// Consume runtime configuration once. Acquisition is fresh per execution;
/// projection and use borrow generated storage through the complete handler.
/// Native owning services/environments close in environment-then-service order.
/// An optional release Effect runs under the existing resource bracket. A
/// stream escaping this use region requires a session owner.
pub fn scoped(env: anytype, input: anytype) Declaration(@TypeOf(env), @TypeOf(input)).Result {
    const Selected = Declaration(@TypeOf(env), @TypeOf(input));
    if (effects.resolveWorkAllocator(Selected.R, env, runtime.services(Selected.R, env)) == null) {
        var abandoned = roles.get("inputs", input);
        ownership.discard(&abandoned);
        return Selected.Result.die(outcomes.Defect.init(.invalid_configuration, diagnostics.missing_runtime_storage));
    }
    var seed = effects.Effect(void, Selected.Result.Error, Selected.R).succeed({});
    return seed.flatMapCapturedOwned(env, Selected.Result.Success, Selected.Stored{ .value = roles.get("inputs", input) }, Selected.run);
}

fn SessionDeclaration(comptime P: type, comptime Carrier: type) type {
    return struct {
        const Info = declarations.Info(Carrier, "withRpcSession");
        const supplied = Info.definition;
        comptime {
            roles.validate(roles.recordType(supplied), "withRpcSession", &.{ "server", "acquire", "project", "use" }, &.{"release"});
        }
        const Server = roles.get("server", supplied);
        comptime {
            if (@TypeOf(Server) != type) @compileError("withRpcSession.server requires the RPC StreamServer type");
            @import("../rpc/stream_server.zig").requireServer(Server);
        }
        const C = Info.Inputs;
        const H = Server.Environment;
        const D = Server.DomainError;
        const Scope = scopes.Scope(D, core_resources.scopeDomainFor(H));
        const use = roles.get("use", supplied);
        const Body = inference.result(use, &.{ *const C, *Scope, *const H }, "withRpcSession.use");
        comptime {
            inference.requireEffect(Body, "withRpcSession.use");
            if (Body.Environment != H or Body.Error != Server.Failure) @compileError("withRpcSession.use requires the selected server's exact error and environment channels");
        }
        fn scopeError(problem: D) Server.Failure {
            return .{ .domain = problem };
        }
        fn managedUse(configuration: *const C, current: *const H) Body {
            return Body.fromOwned(current, configuration, struct {
                fn run(stored: *const *const C, run_env: *const H) outcomes.Exit(Body.Success, Server.Failure) {
                    const svcs = runtime.services(H, run_env);
                    const io = svcs.io orelse return .{ .die = outcomes.Defect.init(.provider_unavailable, diagnostics.provider_unavailable) };
                    const cleanup_alloc = effects.resolveCleanupAllocator(H, run_env, svcs) orelse
                        return .{ .die = outcomes.Defect.init(.invalid_configuration, diagnostics.missing_runtime_storage) };

                    var scope_inst = Scope.init(cleanup_alloc, io);
                    defer scope_inst.deinit();

                    var state: runtime.State = .{ .services = svcs };
                    var body_prog = use(stored.*, &scope_inst, run_env);
                    defer body_prog.deinit();
                    const body_exit = body_prog.runWithState(run_env, &state);

                    state.protection += 1;
                    var cleanup_storage = outcomes.CleanupStorage(D).init(cleanup_alloc);
                    scope_inst.drain(&cleanup_storage);
                    state.protection -= 1;

                    if (cleanup_storage.isEmpty()) return body_exit;
                    var mapped_storage = outcomes.CleanupStorage(Server.Failure).init(cleanup_alloc);
                    const domain_final = cleanup_storage.intoFinalization(.succeeded);
                    const domain_exit = outcomes.Exit(void, D){ .finalization_failed = domain_final };
                    var mapped_exit = outcomes.mapError(void, D, Server.Failure, domain_exit, scopeError);
                    mapped_storage.appendExit(void, &mapped_exit);

                    var primary_body = body_exit;
                    return switch (primary_body) {
                        .success => |*v| blk: {
                            outcomes.discardPayload(v);
                            break :blk .{ .finalization_failed = mapped_storage.intoFinalization(.succeeded) };
                        },
                        .fail => |e| .{ .finalization_failed = mapped_storage.intoFinalization(.{ .failed = e }) },
                        .die => |d| .{ .finalization_failed = mapped_storage.intoFinalization(.{ .defected = d }) },
                        .interrupted => .{ .finalization_failed = mapped_storage.intoFinalization(.was_interrupted) },
                        .finalization_failed => primary_body,
                    };
                }
            }.run);
        }
        const lower_definition = if (roles.has(roles.recordType(supplied), "release")) declarations.metadata(.{
            .acquire = roles.get("acquire", supplied),
            .project = roles.get("project", supplied),
            .use = managedUse,
            .release = roles.get("release", supplied),
        }) else declarations.metadata(.{
            .acquire = roles.get("acquire", supplied),
            .project = roles.get("project", supplied),
            .use = managedUse,
        });
        const Lower = struct { comptime definition: type = lower_definition, inputs: C };
        const Result = Declaration(P, Lower).Result;
    };
}

/// A canonical stream server fixes the reader domain and provider errors. The
/// generated request scope drains its readers and accepted child work before
/// projected environment and middleware service release.
pub fn session(env: anytype, input: anytype) SessionDeclaration(@TypeOf(env), @TypeOf(input)).Result {
    const Selected = SessionDeclaration(@TypeOf(env), @TypeOf(input));
    return scoped(env, Selected.Lower{ .inputs = roles.get("inputs", input) });
}
