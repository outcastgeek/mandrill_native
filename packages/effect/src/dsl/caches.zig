//! Named cache roles prepare domain-tagged fixed-slab `Cache` / `DependencyCache`
//! instances inside `R.memory` and register teardown in the managed `Scope`.
const std = @import("std");
const effects = @import("../core/effect.zig");
const cache = @import("../primitives/cache.zig");
const outcomes = @import("../core/outcome.zig");
const io_types = @import("../io/types.zig");
const rt = @import("../runtime/state.zig");
const diagnostics = @import("../runtime/diagnostics.zig");
const capture_owner = @import("../runtime/capture_owner.zig");
const inference = @import("inference.zig");
const roles = @import("roles.zig");
const ownership = @import("ownership.zig");

fn KeyFromConfig(comptime Config: type) type {
    if (@typeInfo(Config) != .@"struct" or !@hasField(Config, "key_eql")) {
        @compileError("cache.configure requires CacheConfig with typed key_eql callback");
    }
    const Eql = @FieldType(Config, "key_eql");
    if (@typeInfo(Eql) != .pointer or @typeInfo(@typeInfo(Eql).pointer.child) != .@"fn") {
        @compileError("cache.configure key_eql must be a typed function pointer");
    }
    const params = @typeInfo(@typeInfo(Eql).pointer.child).@"fn".param_types;
    if (params.len != 2 or params[0] == null) {
        @compileError("cache.configure key_eql needs an unambiguous key type");
    }
    return params[0].?;
}

fn DepFromFn(comptime FnPtr: type) type {
    if (@typeInfo(FnPtr) != .pointer or @typeInfo(@typeInfo(FnPtr).pointer.child) != .@"fn") {
        @compileError("dependencyCache.configure dep_eql must be a typed function pointer");
    }
    const params = @typeInfo(@typeInfo(FnPtr).pointer.child).@"fn".param_types;
    if (params.len != 2 or params[0] == null) {
        @compileError("dependencyCache.configure dep_eql needs an unambiguous dependency type");
    }
    return params[0].?;
}

fn Factory(
    comptime domain: io_types.IoDomainId,
    comptime T: type,
    comptime R: type,
    comptime supplied: anytype,
    comptime dependent: bool,
) type {
    roles.validate(roles.recordType(supplied), "cache", &.{ "configure", "load" }, &.{});
    ownership.validate(T);
    ownership.requireConcurrent(T, "cache.load");

    const Config = inference.result(roles.get("configure", supplied), &.{ *const T, *const R }, "cache.configure");
    if (@typeInfo(Config) != .@"struct") @compileError("cache.configure requires a typed cache configuration struct");
    if (dependent and (!@hasField(Config, "config") or !@hasField(Config, "max_deps_per_entry") or !@hasField(Config, "dep_eql"))) {
        @compileError("dependencyCache.configure requires .{ config, max_deps_per_entry, dep_eql }");
    }

    const BaseConfig = if (dependent) @FieldType(Config, "config") else Config;
    const Key = KeyFromConfig(BaseConfig);
    const Load = inference.result(roles.get("load", supplied), &.{ *const T, Key, *const R }, "cache.load");
    inference.requireEffect(Load, "cache.load");
    if (Load.Environment != R) @compileError("cache.load environment mismatch; use an explicit projection");
    const E = Load.Error;
    const D = if (dependent) DepFromFn(@FieldType(Config, "dep_eql")) else void;
    const A = if (dependent) blk: {
        if (@typeInfo(Load.Success) != .@"struct" or !@hasField(Load.Success, "value") or !@hasField(Load.Success, "deps")) {
            @compileError("dependencyCache.load requires DependencyCache.LoadedValue");
        }
        break :blk @FieldType(Load.Success, "value");
    } else Load.Success;

    const Core = if (dependent)
        cache.DependencyCache(Key, A, D, E, domain)
    else
        cache.Cache(Key, A, E, domain);

    if (dependent) {
        if (BaseConfig != cache.CacheConfig(Key, E) or Load.Success != Core.LoadedValue) {
            @compileError("dependencyCache roles must agree with CacheConfig and LoadedValue contracts");
        }
    } else if (Config != cache.CacheConfig(Key, E)) {
        @compileError("cache.configure key/error policy must match cache.load");
    }

    ownership.validate(A);
    if (ownership.containsOwned(A) and !ownership.declaresOwned(A)) {
        @compileError("cache.load owning success requires declared payload ownership before Effect composition; use dsl.ownership.Capture for a generated composite owner");
    }

    const InputsOwner = capture_owner.Owner(ownership.Capture(T));

    const Holder = struct {
        alloc: std.mem.Allocator,
        inputs: InputsOwner,
        core: Core,

        fn finalize(raw: *anyopaque) outcomes.Exit(void, E) {
            const self: *@This() = @ptrCast(@alignCast(raw));
            const alloc = self.alloc;
            self.core.deinit(alloc);
            self.inputs.deinit();
            alloc.destroy(self);
            return .{ .success = {} };
        }
    };

    return struct {
        pub const Out = effects.Effect(*Core, E, R);
        pub const CacheType = Core;

        fn configure(inputs: *const T, current: *const R) Config {
            return roles.get("configure", supplied)(inputs, current);
        }

        fn make(env: *const R, scope: anytype, inputs: T) Out {
            comptime effects.requireWorkMemory(R, "dsl.caches.make");
            const ScopeT = @typeInfo(@TypeOf(scope)).pointer.child;
            comptime {
                if (@typeInfo(ScopeT) != .@"struct" or !@hasDecl(ScopeT, "io_domain") or ScopeT.io_domain != domain) {
                    @compileError("cache scope must match cache IoDomainId");
                }
            }
            const svcs = rt.services(R, env);
            const build_alloc = effects.resolveWorkAllocator(R, env, svcs) orelse {
                var abandoned = inputs;
                ownership.discard(&abandoned);
                return Out.die(outcomes.Defect.init(.invalid_configuration, diagnostics.missing_runtime_storage));
            };

            const Node = struct {
                header: rt.DescriptionNode,
                inputs: InputsOwner,
                scope_ptr: *ScopeT,

                fn destroy(header: *rt.DescriptionNode) void {
                    const node: *@This() = @alignCast(@fieldParentPtr("header", header));
                    node.inputs.deinit();
                    header.allocator.destroy(node);
                }

                fn ready(current: *const R, val: Out.Value, state: *rt.State) outcomes.Exit(*Core, E) {
                    const node: *const @This() = @ptrCast(@alignCast(val.borrowed));
                    const active_svcs = state.services.inherit(rt.services(R, current));
                    const alloc = effects.resolveWorkAllocator(R, current, active_svcs) orelse
                        return .{ .die = outcomes.Defect.init(.invalid_configuration, diagnostics.missing_runtime_storage) };
                    const io = active_svcs.io orelse
                        return .{ .die = outcomes.Defect.init(.provider_unavailable, diagnostics.provider_unavailable) };

                    const retained_inputs = node.inputs.retainClone();
                    const holder = alloc.create(Holder) catch {
                        var drop_inputs = retained_inputs;
                        drop_inputs.deinit();
                        return .{ .die = outcomes.Defect.out_of_memory(diagnostics.allocation_failed) };
                    };
                    holder.* = .{ .alloc = alloc, .inputs = retained_inputs, .core = undefined };

                    const cfg = configure(&holder.inputs.borrow().value, current);
                    const prepared: Core = if (comptime dependent)
                        Core.prepare(alloc, io, cfg.config, cfg.max_deps_per_entry, cfg.dep_eql) catch |err| {
                            holder.inputs.deinit();
                            alloc.destroy(holder);
                            return .{ .die = outcomes.Defect.init(.invalid_configuration, @errorName(err)) };
                        }
                    else
                        Core.prepare(alloc, io, cfg) catch |err| {
                            holder.inputs.deinit();
                            alloc.destroy(holder);
                            return .{ .die = outcomes.Defect.init(.invalid_configuration, @errorName(err)) };
                        };
                    holder.core = prepared;

                    node.scope_ptr.register(.{
                        .data = @ptrCast(holder),
                        .run = Holder.finalize,
                    }) catch |err| {
                        holder.core.deinit(alloc);
                        holder.inputs.deinit();
                        alloc.destroy(holder);
                        return .{ .die = outcomes.Defect.init(.invalid_configuration, @errorName(err)) };
                    };

                    return .{ .success = &holder.core };
                }
            };

            const inputs_owner = InputsOwner.create(build_alloc, .{ .value = inputs }) catch {
                return Out.die(outcomes.Defect.out_of_memory(diagnostics.allocation_failed));
            };
            const node = build_alloc.create(Node) catch {
                var abandoned = inputs_owner;
                abandoned.deinit();
                return Out.die(outcomes.Defect.out_of_memory(diagnostics.allocation_failed));
            };
            node.* = .{
                .header = .{
                    .previous = null,
                    .allocator = build_alloc,
                    .destroy = Node.destroy,
                    .origin = .runtime,
                },
                .inputs = inputs_owner,
                .scope_ptr = scope,
            };
            return .{
                .value = .{ .borrowed = @ptrCast(node) },
                .ready = Node.ready,
                .ownership = &node.header,
            };
        }
    };
}

pub fn make(
    comptime domain: io_types.IoDomainId,
    env: anytype,
    scope: anytype,
    inputs: anytype,
    comptime supplied: anytype,
) Factory(domain, @TypeOf(inputs), @typeInfo(@TypeOf(env)).pointer.child, supplied, false).Out {
    return Factory(domain, @TypeOf(inputs), @typeInfo(@TypeOf(env)).pointer.child, supplied, false).make(env, scope, inputs);
}

pub fn makeDependent(
    comptime domain: io_types.IoDomainId,
    env: anytype,
    scope: anytype,
    inputs: anytype,
    comptime supplied: anytype,
) Factory(domain, @TypeOf(inputs), @typeInfo(@TypeOf(env)).pointer.child, supplied, true).Out {
    return Factory(domain, @TypeOf(inputs), @typeInfo(@TypeOf(env)).pointer.child, supplied, true).make(env, scope, inputs);
}
