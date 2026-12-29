//! Comptime environment field projectors and structural delegators.
//! Eliminates repetitive single-field projector functions across consumers.

const std = @import("std");
const effects = @import("../core/effect.zig");

/// Build a comptime projector for field `name` of `R`.
/// Returns `@FieldType(R, name)` directly for pointer/slice fields, or
/// `*const @FieldType(R, name)` for value fields.
/// Fails at compile time if `R` does not declare `name`.
pub fn field(comptime R: type, comptime name: []const u8) fn (*const R) if (@typeInfo(@FieldType(R, name)) == .pointer) @FieldType(R, name) else *const @FieldType(R, name) {
    comptime {
        if (R == void or @typeInfo(R) != .@"struct" or !@hasField(R, name)) {
            @compileError("dsl.env.field: type " ++ @typeName(R) ++ " has no field '" ++ name ++ "'");
        }
    }
    if (comptime @typeInfo(@FieldType(R, name)) == .pointer) {
        return struct {
            fn project(env: *const R) @FieldType(R, name) {
                return @field(env.*, name);
            }
        }.project;
    }
    return struct {
        fn project(env: *const R) *const @FieldType(R, name) {
            return &@field(env.*, name);
        }
    }.project;
}

/// Build an Effect projecting `&env.<name>` with error type `E`.
pub fn borrowField(
    comptime E: type,
    comptime R: type,
    comptime name: []const u8,
) effects.Effect(*const @FieldType(R, name), E, R) {
    return effects.Effect(*const @FieldType(R, name), E, R).sync(field(R, name));
}

/// Delegate an Effect returning `Inner` from `env.<name>` into outer environment `R`.
pub fn delegate(
    comptime R: type,
    comptime name: []const u8,
    comptime inner: anytype,
) effects.Effect(@TypeOf(inner).Success, @TypeOf(inner).Error, R) {
    const Inner = @TypeOf(inner);
    comptime {
        if (!effects.isEffect(Inner)) {
            @compileError("dsl.env.delegate expects an Effect; got " ++ @typeName(Inner));
        }
        if (R == void or @typeInfo(R) != .@"struct" or !@hasField(R, name)) {
            @compileError("dsl.env.delegate: type " ++ @typeName(R) ++ " has no field '" ++ name ++ "'");
        }
        const FieldT = @FieldType(R, name);
        if (FieldT != Inner.Environment and FieldT != *const Inner.Environment and FieldT != *Inner.Environment) {
            @compileError("dsl.env.delegate: field '" ++ name ++ "' has type " ++ @typeName(FieldT) ++ ", expected " ++ @typeName(Inner.Environment));
        }
    }
    return inner.provideSome(R, struct {
        fn project(env: *const R) Inner.Environment {
            const val = @field(env.*, name);
            const FieldT = @FieldType(R, name);
            return if (comptime FieldT == Inner.Environment) val else val.*;
        }
    }.project);
}
