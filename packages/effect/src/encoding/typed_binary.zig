//! Schema-derived binary payloads for explicitly supported Zig value shapes.
//! The comptime type is the representation schema: fields use declaration
//! order; scalars are fixed-width big endian; optionals carry a presence byte;
//! slices carry a u32 count; enum tags use u32; arrays have their type-level
//! fixed count. A
//! caller-supplied stable schema name identifies that exact shape on the wire.
//! Changing a field type/order requires a new name or a caller migration.
const std = @import("std");
const outcomes = @import("../core/outcome.zig");
const mem_buffer = @import("../memory/buffer.zig");
const Issue = @import("../schema/schema_issue.zig").Issue;
const frame = @import("schema_binary.zig");

/// Count uses `u32` as its stable representation in this module.
pub const Count = u32;
/// Explicit limits for frame bytes, collection items, and nesting depth.
pub const Limits = struct {
    frame: frame.Limits,
    max_collection_items: usize,
    max_depth: usize,

    /// Check whether this value satisfies its structural invariants.
    /// Parameters:
    /// - `self: Limits`: Receiver passed by value: the struct itself is copied, while any referenced storage keeps its original ownership and lifetime.
    /// Returns (`bool`): `true` when frame limits validate and collection/depth bounds are positive.
    pub fn valid(self: Limits) bool {
        return self.frame.valid() and self.max_collection_items > 0 and self.max_depth > 0;
    }
};

fn supported(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .bool, .void => true,
        .int => |info| info.bits == 8 or info.bits == 16 or info.bits == 32 or
            info.bits == 64 or info.bits == 128,
        .float => |info| info.bits == 16 or info.bits == 32 or info.bits == 64 or info.bits == 128,
        .@"enum" => |info| blk: {
            inline for (info.field_values) |tag_value| {
                if (tag_value < 0 or tag_value > std.math.maxInt(u32)) break :blk false;
            }
            break :blk true;
        },
        .optional => |info| supported(info.child),
        .array => |info| supported(info.child),
        .pointer => |info| info.size == .slice and info.attrs.@"const" and supported(info.child),
        .@"struct" => |info| blk: {
            inline for (info.field_types, info.field_attrs) |Field, attrs| if (attrs.@"comptime" or !supported(Field)) break :blk false;
            break :blk true;
        },
        .@"union" => |info| blk: {
            if (info.tag_type == null) break :blk false;
            inline for (info.field_types) |Field| if (!supported(Field)) break :blk false;
            break :blk true;
        },
        else => false,
    };
}

fn appendByte(out: *std.ArrayList(u8), allocator: std.mem.Allocator, byte: u8, max: usize) error{ OutOfMemory, Limit }!void {
    if (out.items.len >= max) return error.Limit;
    try out.append(allocator, byte);
}

fn appendUnsigned(out: *std.ArrayList(u8), allocator: std.mem.Allocator, value: anytype, max: usize) error{ OutOfMemory, Limit }!void {
    const U = @TypeOf(value);
    const width = @sizeOf(U);
    const next = std.math.add(usize, out.items.len, width) catch return error.Limit;
    if (next > max) return error.Limit;
    var index: usize = width;
    while (index > 0) {
        index -= 1;
        try out.append(allocator, @truncate(value >> @intCast(index * @bitSizeOf(u8))));
    }
}

fn encodeValue(comptime T: type, value: T, out: *std.ArrayList(u8), allocator: std.mem.Allocator, limits: Limits, depth: usize) error{ OutOfMemory, Limit, InvalidValue }!void {
    if (depth >= limits.max_depth) return error.Limit;
    switch (@typeInfo(T)) {
        .void => {},
        .bool => try appendByte(out, allocator, if (value) 1 else 0, limits.frame.max_payload_bytes),
        .int => |info| {
            const U = @Int(.unsigned, info.bits);
            const bits: U = if (info.signedness == .signed) @bitCast(value) else value;
            try appendUnsigned(out, allocator, bits, limits.frame.max_payload_bytes);
        },
        .float => |info| {
            if (!std.math.isFinite(value)) return error.InvalidValue;
            const U = @Int(.unsigned, info.bits);
            try appendUnsigned(out, allocator, @as(U, @bitCast(value)), limits.frame.max_payload_bytes);
        },
        .@"enum" => |info| {
            const tag = @backingInt(value);
            if (info.mode == .nonexhaustive) {
                var valid = false;
                inline for (info.field_values) |known| if (tag == known) {
                    valid = true;
                };
                if (!valid) return error.InvalidValue;
            }
            try appendUnsigned(out, allocator, @as(u32, @intCast(tag)), limits.frame.max_payload_bytes);
        },
        .optional => |info| {
            if (value) |present| {
                try appendByte(out, allocator, 1, limits.frame.max_payload_bytes);
                try encodeValue(info.child, present, out, allocator, limits, depth + 1);
            } else try appendByte(out, allocator, 0, limits.frame.max_payload_bytes);
        },
        .array => |info| {
            if (info.len > limits.max_collection_items) return error.Limit;
            for (value) |item| try encodeValue(info.child, item, out, allocator, limits, depth + 1);
        },
        .pointer => |info| {
            if (value.len > limits.max_collection_items or value.len > std.math.maxInt(Count)) return error.Limit;
            try appendUnsigned(out, allocator, @as(Count, @intCast(value.len)), limits.frame.max_payload_bytes);
            for (value) |item| try encodeValue(info.child, item, out, allocator, limits, depth + 1);
        },
        .@"struct" => |info| inline for (info.field_names, info.field_types, info.field_attrs) |field_name, Field, attrs| {
            if (!attrs.@"comptime") try encodeValue(Field, @field(value, field_name), out, allocator, limits, depth + 1);
        },
        .@"union" => |info| {
            try encodeValue(info.tag_type.?, std.meta.activeTag(value), out, allocator, limits, depth + 1);
            switch (value) {
                inline else => |payload| try encodeValue(@TypeOf(payload), payload, out, allocator, limits, depth + 1),
            }
        },
        else => unreachable,
    }
}

const Cursor = struct {
    bytes: []const u8,
    index: usize = 0,

    fn take(self: *Cursor, count: usize) error{Invalid}![]const u8 {
        const end = std.math.add(usize, self.index, count) catch return error.Invalid;
        if (end > self.bytes.len) return error.Invalid;
        const view = self.bytes[self.index..end];
        self.index = end;
        return view;
    }
};

fn readUnsigned(comptime U: type, cursor: *Cursor) error{Invalid}!U {
    const bytes = try cursor.take(@sizeOf(U));
    var value: U = bytes[0];
    if (comptime @sizeOf(U) > @sizeOf(u8)) {
        for (bytes[1..]) |byte| value = (value << @bitSizeOf(u8)) | byte;
    }
    return value;
}

fn decodeValue(comptime T: type, allocator: std.mem.Allocator, cursor: *Cursor, limits: Limits, depth: usize) error{ Invalid, OutOfMemory }!T {
    if (depth >= limits.max_depth) return error.Invalid;
    return switch (@typeInfo(T)) {
        .void => {},
        .bool => blk: {
            const byte = (try cursor.take(@sizeOf(u8)))[0];
            if (byte > 1) return error.Invalid;
            break :blk byte == 1;
        },
        .int => |info| blk: {
            const U = @Int(.unsigned, info.bits);
            const bits = try readUnsigned(U, cursor);
            break :blk if (info.signedness == .signed) @as(T, @bitCast(bits)) else @as(T, bits);
        },
        .float => |info| blk: {
            const value: T = @bitCast(try readUnsigned(@Int(.unsigned, info.bits), cursor));
            if (!std.math.isFinite(value)) return error.Invalid;
            break :blk value;
        },
        .@"enum" => |info| blk: {
            const tag = try readUnsigned(u32, cursor);
            inline for (info.field_values) |tag_value| {
                if (tag == tag_value) break :blk @fromBackingInt(@as(info.tag_type, @intCast(tag)));
            }
            return error.Invalid;
        },
        .optional => |info| blk: {
            const marker = (try cursor.take(@sizeOf(u8)))[0];
            if (marker == 0) break :blk null;
            if (marker != 1) return error.Invalid;
            break :blk try decodeValue(info.child, allocator, cursor, limits, depth + 1);
        },
        .array => |info| blk: {
            if (info.len > limits.max_collection_items) return error.Invalid;
            var result: T = undefined;
            var decoded_count: usize = 0;
            errdefer {
                for (result[0..decoded_count]) |item| freeValue(info.child, item, allocator);
            }
            for (&result) |*slot| {
                slot.* = try decodeValue(info.child, allocator, cursor, limits, depth + 1);
                decoded_count += 1;
            }
            break :blk result;
        },
        .pointer => |info| blk: {
            const count: usize = try readUnsigned(Count, cursor);
            if (count > limits.max_collection_items) return error.Invalid;
            const items = try allocator.alloc(info.child, count);
            var decoded_count: usize = 0;
            errdefer {
                for (items[0..decoded_count]) |item| freeValue(info.child, item, allocator);
                allocator.free(items);
            }
            for (items) |*slot| {
                slot.* = try decodeValue(info.child, allocator, cursor, limits, depth + 1);
                decoded_count += 1;
            }
            break :blk items;
        },
        .@"struct" => |info| blk: {
            var result: T = undefined;
            inline for (info.field_names, info.field_types, info.field_attrs, 0..) |field_name, Field, attrs, idx| {
                if (!attrs.@"comptime") {
                    errdefer {
                        inline for (info.field_names, info.field_types, info.field_attrs, 0..) |prev_name, PrevField, prev_attrs, prev_idx| {
                            if (prev_idx < idx and !prev_attrs.@"comptime") {
                                freeValue(PrevField, @field(result, prev_name), allocator);
                            }
                        }
                    }
                    @field(result, field_name) = try decodeValue(Field, allocator, cursor, limits, depth + 1);
                }
            }
            break :blk result;
        },
        .@"union" => |info| blk: {
            const tag = try decodeValue(info.tag_type.?, allocator, cursor, limits, depth + 1);
            inline for (info.field_names, info.field_types) |field_name, Field| {
                if (tag == @field(info.tag_type.?, field_name)) {
                    const payload = try decodeValue(Field, allocator, cursor, limits, depth + 1);
                    break :blk @unionInit(T, field_name, payload);
                }
            }
            return error.Invalid;
        },
        else => unreachable,
    };
}

fn freeValue(comptime T: type, value: T, allocator: std.mem.Allocator) void {
    switch (@typeInfo(T)) {
        .void, .bool, .int, .float, .@"enum" => {},
        .optional => |info| if (value) |item| freeValue(info.child, item, allocator),
        .array => |info| {
            for (value) |item| freeValue(info.child, item, allocator);
        },
        .pointer => |info| {
            for (value) |item| freeValue(info.child, item, allocator);
            allocator.free(value);
        },
        .@"struct" => |info| inline for (info.field_names, info.field_types, info.field_attrs) |field_name, Field, attrs| {
            if (!attrs.@"comptime") freeValue(Field, @field(value, field_name), allocator);
        },
        .@"union" => switch (value) {
            inline else => |payload| freeValue(@TypeOf(payload), payload, allocator),
        },
        else => unreachable,
    }
}

/// All variable-size fields are allocated explicitly from the caller-supplied
/// `allocator` (drawn from sealed `R.memory` or a caller-owned
/// `std.heap.FixedBufferAllocator`) and released recursively by `deinit()`.
/// Move the owner as a unit; do not retain fields after `deinit()`.
///
/// Parameters:
/// - `T: comptime type`: Value type stored or transported by the returned component.
/// Returns (`type`): decoded value owner retaining the explicit allocator for variable-size fields.
pub fn Decoded(comptime T: type) type {
    return struct {
        const Self = @This();
        /// Ownership witness permitting safely owned decoded values to escape an Effect root channel.
        pub const effect_output_owner_witness = true;
        /// Ownership marker read by `Exit`/`Result` cleanup helpers; this payload implements `deinit`
        /// and must be released after use.
        pub const effect_owned_payload = true;
        value: T,
        allocator: std.mem.Allocator,

        /// Release all variable-size allocations owned by this value.
        /// Parameters:
        /// - `self: *Self`: Mutable borrowed receiver; this method may change or invalidate its state, as specified in the operation contract.
        /// Returns (`void`): no value.
        pub fn deinit(self: *Self) void {
            freeValue(T, self.value, self.allocator);
            self.* = undefined;
        }

        /// Duplicate this value into its explicit allocator; marked owning payloads are cloned recursively.
        /// Parameters:
        /// - `self: *const Self`: Borrowed receiver; the caller keeps the referenced object alive through this call, and this pointer cannot mutate it.
        /// Returns (`error{OutOfMemory}!Self`): copied value on success; `OutOfMemory` if owned storage could not be cloned. The source remains valid.
        pub fn clone(self: *const Self) error{OutOfMemory}!Self {
            return .{
                .value = try cloneValue(T, self.value, self.allocator),
                .allocator = self.allocator,
            };
        }
    };
}

fn cloneValue(comptime T: type, value: T, allocator: std.mem.Allocator) error{OutOfMemory}!T {
    return switch (@typeInfo(T)) {
        .void, .bool, .int, .float, .@"enum" => value,
        .optional => |info| if (value) |item| try cloneValue(info.child, item, allocator) else null,
        .array => |info| blk: {
            var result: T = undefined;
            var copied: usize = 0;
            errdefer {
                for (result[0..copied]) |item| freeValue(info.child, item, allocator);
            }
            for (value, 0..) |item, index| {
                result[index] = try cloneValue(info.child, item, allocator);
                copied += 1;
            }
            break :blk result;
        },
        .pointer => |info| blk: {
            const items = try allocator.alloc(info.child, value.len);
            var copied: usize = 0;
            errdefer {
                for (items[0..copied]) |item| freeValue(info.child, item, allocator);
                allocator.free(items);
            }
            for (value, items) |item, *slot| {
                slot.* = try cloneValue(info.child, item, allocator);
                copied += 1;
            }
            break :blk items;
        },
        .@"struct" => |info| blk: {
            var result: T = undefined;
            inline for (info.field_names, info.field_types, info.field_attrs, 0..) |field_name, Field, attrs, idx| {
                if (!attrs.@"comptime") {
                    errdefer {
                        inline for (info.field_names, info.field_types, info.field_attrs, 0..) |prev_name, PrevField, prev_attrs, prev_idx| {
                            if (prev_idx < idx and !prev_attrs.@"comptime") {
                                freeValue(PrevField, @field(result, prev_name), allocator);
                            }
                        }
                    }
                    @field(result, field_name) = try cloneValue(Field, @field(value, field_name), allocator);
                }
            }
            break :blk result;
        },
        .@"union" => switch (value) {
            inline else => |payload, tag| @unionInit(T, @tagName(tag), try cloneValue(@TypeOf(payload), payload, allocator)),
        },
        else => unreachable,
    };
}

/// Define a typed codec with its compile-time value and representation types.
/// Parameters:
/// - `T: comptime type`: Value type stored or transported by the returned component.
/// - `schema_name: comptime []const u8`: Compile-time typed codec/schema fixing the corresponding decoded and encoded
///   value types.
/// Returns (`type`): binary codec derived from the compile-time Zig value shape and explicit limits.
pub fn Codec(comptime T: type, comptime schema_name: []const u8) type {
    comptime {
        if (!supported(T)) @compileError("binary schema supports only scalar, enum, optional, array, immutable slice, struct and tagged-union values");
        if (schema_name.len == 0 or !std.unicode.utf8ValidateSlice(schema_name))
            @compileError("binary schema name must be nonempty UTF-8");
    }
    return struct {
        /// Encode a value into its wire representation.
        /// Parameters:
        /// - `allocator: std.mem.Allocator`: Explicit allocator drawn from sealed `R.memory` or caller-owned bounded scratch storage.
        /// - `value: *const T`: Borrowed input; keep its owner alive until the operation has copied or
        ///   joined it.
        /// - `limits: Limits`: Caller-selected, validated behavior or resource bounds; no hidden default
        ///   is installed.
        /// Returns (`outcomes.Exit(outcomes.OwnedSlice(u8), Issue)`): Carries `outcomes.OwnedSlice(u8)` on `.success` or `Issue` on `.fail`; `.die`, `.interrupt`, and `.cleanup` preserve other terminal causes.
        pub fn encode(allocator: std.mem.Allocator, value: *const T, limits: Limits) outcomes.Exit(outcomes.OwnedSlice(u8), Issue) {
            if (!limits.valid()) return .{ .fail = Issue.pure(.definition, .size_limit) };
            var payload: std.ArrayList(u8) = .empty;
            defer payload.deinit(allocator);
            encodeValue(T, value.*, &payload, allocator, limits, 0) catch |problem| return switch (problem) {
                error.OutOfMemory => .{ .die = outcomes.Defect.out_of_memory("typed_binary encode allocation failed") },
                error.Limit => .{ .fail = Issue.pure(.encode, .size_limit) },
                error.InvalidValue => .{ .fail = Issue.pure(.encode, .invalid_number) },
            };
            return frame.encode(allocator, schema_name, payload.items, limits.frame);
        }

        /// Decode a value from its wire representation into `allocator` (drawn from
        /// sealed `R.memory` or a caller-owned `std.heap.FixedBufferAllocator`).
        /// Parameters:
        /// - `allocator: std.mem.Allocator`: Explicit allocator owning all variable-size decoded slices.
        /// - `bytes: []const u8`: Borrowed input; keep its owner alive until decode returns.
        /// - `limits: Limits`: Caller-selected, validated behavior or resource bounds; no hidden default
        ///   is installed.
        /// Returns (`outcomes.Exit(Decoded(T), Issue)`): Carries `Decoded(T)` on `.success` or `Issue` on `.fail`; `.die`, `.interrupt`, and `.cleanup` preserve other terminal causes.
        pub fn decode(allocator: std.mem.Allocator, bytes: []const u8, limits: Limits) outcomes.Exit(Decoded(T), Issue) {
            if (!limits.valid()) return .{ .fail = Issue.pure(.definition, .size_limit) };
            const view = switch (frame.inspect(bytes, limits.frame)) {
                .ok => |value| value,
                .err => |problem| return .{ .fail = problem },
            };
            if (!std.mem.eql(u8, view.schema_name, schema_name))
                return .{ .fail = Issue.pure(.decode, .incompatible_version) };
            var cursor: Cursor = .{ .bytes = view.payload };
            const decoded = decodeValue(T, allocator, &cursor, limits, 0) catch |problem| return switch (problem) {
                error.OutOfMemory => .{ .die = outcomes.Defect.out_of_memory("typed_binary decode allocation failed") },
                error.Invalid => .{ .fail = Issue.pure(.decode, .invalid_value) },
            };
            if (cursor.index != view.payload.len) {
                freeValue(T, decoded, allocator);
                return .{ .fail = Issue.pure(.decode, .invalid_value) };
            }
            return .{ .success = .{ .value = decoded, .allocator = allocator } };
        }

        /// Decode directly from a borrowed `BufferLease` without copying the encoded frame.
        pub fn decodeFromBufferLease(
            allocator: std.mem.Allocator,
            lease: *const mem_buffer.BufferLease,
            limits: Limits,
        ) outcomes.Exit(Decoded(T), Issue) {
            return decode(allocator, lease.asSlice(), limits);
        }

        /// Decode using a caller-owned `std.heap.FixedBufferAllocator` scratch allocator.
        /// The caller must keep `fba` alive until `Decoded(T).deinit()` completes.
        pub fn decodeFromFba(
            fba: *std.heap.FixedBufferAllocator,
            bytes: []const u8,
            limits: Limits,
        ) outcomes.Exit(Decoded(T), Issue) {
            return decode(fba.allocator(), bytes, limits);
        }
    };
}
