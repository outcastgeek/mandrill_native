//! Provider-neutral configuration lookup allocated strictly from `R.memory`.
//!
//! No ambient environment variables, filesystems, or global allocators are read.
//! Callers inject a `Config` provider vtable and pass a `std.mem.Allocator`
//! drawn from sealed `R.memory` (or use `getEffect` to bind `R.memory` directly).

const std = @import("std");
const mem = @import("../memory/memory.zig");
const effects = @import("../core/effect.zig");
const outcomes = @import("../core/outcome.zig");

/// Typed failures returned by configuration lookups and parsers.
pub const ConfigError = error{
    Missing,
    Invalid,
    SourceFailure,
    Memory,
};

/// Provider-neutral configuration capability.
pub const Config = struct {
    userdata: ?*anyopaque,
    vtable: *const VTable,

    /// Callback interface implemented by concrete configuration providers.
    /// Providers copy returned bytes into the caller-supplied `alloc` drawn
    /// from `R.memory` and never retain references to temporary key slices.
    pub const VTable = struct {
        get: *const fn (?*anyopaque, []const u8, std.mem.Allocator) ConfigError!outcomes.OwnedSlice(u8),
    };

    /// Wrap a caller-supplied configuration provider without taking ownership.
    pub fn fromProvider(data: ?*anyopaque, vtable: *const VTable) Config {
        return .{
            .userdata = data,
            .vtable = vtable,
        };
    }

    /// Fetch the raw value for `key` into an `OwnedSlice(u8)` allocated from `alloc`.
    pub fn getString(
        self: Config,
        alloc: std.mem.Allocator,
        key: []const u8,
    ) ConfigError!outcomes.OwnedSlice(u8) {
        if (key.len == 0) return error.Invalid;
        return self.vtable.get(self.userdata, key, alloc);
    }

    /// Fetch and strictly parse `key` as base-10 integer type `T`.
    /// Releases the temporary owned byte slice before returning.
    pub fn getInt(
        self: Config,
        comptime T: type,
        alloc: std.mem.Allocator,
        key: []const u8,
    ) ConfigError!T {
        comptime {
            if (@typeInfo(T) != .int) {
                @compileError("Config.getInt requires an integer type");
            }
        }
        var raw = try self.getString(alloc, key);
        defer raw.deinit();
        return std.fmt.parseInt(T, raw.asSlice(), 10) catch return error.Invalid;
    }

    /// Fetch and strictly parse `key` as finite floating-point type `T`.
    /// Releases the temporary owned byte slice before returning.
    pub fn getFloat(
        self: Config,
        comptime T: type,
        alloc: std.mem.Allocator,
        key: []const u8,
    ) ConfigError!T {
        comptime {
            if (@typeInfo(T) != .float) {
                @compileError("Config.getFloat requires a floating-point type");
            }
        }
        var raw = try self.getString(alloc, key);
        defer raw.deinit();
        const parsed = std.fmt.parseFloat(T, raw.asSlice()) catch return error.Invalid;
        if (!std.math.isFinite(parsed)) return error.Invalid;
        return parsed;
    }

    /// Fetch and strictly parse `key` as `"true"` or `"false"`.
    /// Releases the temporary owned byte slice before returning.
    pub fn getBool(
        self: Config,
        alloc: std.mem.Allocator,
        key: []const u8,
    ) ConfigError!bool {
        var raw = try self.getString(alloc, key);
        defer raw.deinit();
        const slice = raw.asSlice();
        if (std.mem.eql(u8, slice, "true")) return true;
        if (std.mem.eql(u8, slice, "false")) return false;
        return error.Invalid;
    }

    /// Build a lazy `Effect` looking up `key` using `env.config` and allocating
    /// the returned `OwnedSlice(u8)` strictly from `env.memory.allocator(region)`.
    pub fn getEffect(
        comptime R: type,
        comptime region: mem.RegionId,
        comptime key: []const u8,
    ) effects.Effect(outcomes.OwnedSlice(u8), ConfigError, R) {
        comptime {
            if (R == void or @typeInfo(R) != .@"struct") {
                @compileError("Config.getEffect requires a struct environment R");
            }
            if (@hasField(R, "allocator")) {
                @compileError("Config.getEffect rejects legacy R.allocator; pass sealed memory: Memory");
            }
            if (!@hasField(R, "memory") or @FieldType(R, "memory") != mem.Memory) {
                @compileError("Config.getEffect requires sealed memory: Memory in R");
            }
            if (!@hasField(R, "config") or @FieldType(R, "config") != Config) {
                @compileError("Config.getEffect requires config: Config in R");
            }
            if (key.len == 0) {
                @compileError("Config.getEffect requires a non-empty key");
            }
        }
        return effects.Effect(outcomes.OwnedSlice(u8), ConfigError, R).fromOutcome(struct {
            fn fetch(env: *const R) outcomes.Exit(outcomes.OwnedSlice(u8), ConfigError) {
                const alloc = env.memory.allocator(region) catch return .{ .fail = error.Memory };
                const val = env.config.getString(alloc, key) catch |err| return .{ .fail = err };
                return .{ .success = val };
            }
        }.fetch);
    }
};

/// Simple borrowed key-value slice provider backed by caller-owned entries.
pub const SliceProvider = struct {
    pub const Entry = struct {
        key: []const u8,
        value: []const u8,
    };

    entries: []const Entry,

    const vtable: Config.VTable = .{
        .get = getImpl,
    };

    /// Wrap a borrowed slice of `Entry` records.
    pub fn init(entries: []const Entry) SliceProvider {
        return .{ .entries = entries };
    }

    /// Expose this `SliceProvider` as a `Config` capability.
    pub fn config(self: *const SliceProvider) Config {
        return Config.fromProvider(@ptrCast(@constCast(self)), &vtable);
    }

    fn getImpl(
        raw: ?*anyopaque,
        key: []const u8,
        alloc: std.mem.Allocator,
    ) ConfigError!outcomes.OwnedSlice(u8) {
        const self: *const SliceProvider = @ptrCast(@alignCast(raw.?));
        for (self.entries) |entry| {
            if (std.mem.eql(u8, entry.key, key)) {
                const copy = alloc.dupe(u8, entry.value) catch return error.Memory;
                return outcomes.OwnedSlice(u8).init(alloc, copy);
            }
        }
        return error.Missing;
    }
};
