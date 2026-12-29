//! Comptime error-union tagging and cleanup-on-map helpers.
//! Eliminates repetitive single-tag mapper micro-functions.

const std = @import("std");
const outcomes = @import("../core/outcome.zig");

fn requireUnionTag(comptime Target: type, comptime tag_name: std.meta.Tag(Target), comptime op: []const u8) type {
    comptime {
        if (@typeInfo(Target) != .@"union" or @typeInfo(Target).@"union".tag_type == null) {
            @compileError(op ++ " requires a tagged union target; got " ++ @typeName(Target));
        }
        return @FieldType(Target, @tagName(tag_name));
    }
}

/// Build a pure mapper `fn (Payload) Target` wrapping values in `@unionInit(Target, tag_name, v)`.
pub fn tag(
    comptime Target: type,
    comptime tag_name: std.meta.Tag(Target),
) fn (requireUnionTag(Target, tag_name, "dsl.err.tag")) Target {
    const Payload = comptime requireUnionTag(Target, tag_name, "dsl.err.tag");
    return struct {
        fn map(err: Payload) Target {
            return @unionInit(Target, @tagName(tag_name), err);
        }
    }.map;
}

/// Build a mapper `fn (Source) Target` that releases any owned error payload
/// before returning a plain enum tag or a tagged-union variant.
pub fn deinitTo(
    comptime Target: type,
    comptime tag_name: if (@typeInfo(Target) == .@"enum") Target else std.meta.Tag(Target),
    comptime Source: type,
) fn (Source) Target {
    comptime {
        const info = @typeInfo(Target);
        if (info == .@"enum") {
            return struct {
                fn map(src: Source) Target {
                    var owned = src;
                    outcomes.discardPayload(&owned);
                    return tag_name;
                }
            }.map;
        }
        if (info != .@"union" or info.@"union".tag_type == null) {
            @compileError("dsl.err.deinitTo requires an enum or tagged union target; got " ++ @typeName(Target));
        }
    }
    const FieldT = @FieldType(Target, @tagName(tag_name));
    return struct {
        fn map(src: Source) Target {
            var owned = src;
            outcomes.discardPayload(&owned);
            if (comptime FieldT == void) {
                return @unionInit(Target, @tagName(tag_name), {});
            }
            if (comptime FieldT == Source) {
                return @unionInit(Target, @tagName(tag_name), src);
            }
            @compileError("dsl.err.deinitTo target field '" ++ @tagName(tag_name) ++ "' must be void or match source type " ++ @typeName(Source));
        }
    }.map;
}
