//! Explicit remote-defect payload: one kind discriminator followed by UTF-8
//! diagnostic bytes. The envelope's payload bound applies before decoding.
const std = @import("std");
const outcomes = @import("../../core/outcome.zig");
const diagnostics = @import("../../runtime/diagnostics.zig");
const Protocol = @import("../rpc_error.zig").Protocol;
const RemoteDefect = @import("../rpc_error.zig").RemoteDefect;

/// Encode a defect payload using an explicit regional allocator (drawn from `R.memory`).
pub fn encode(allocator: std.mem.Allocator, defect: outcomes.Defect, max_payload_bytes: usize) outcomes.Exit(outcomes.OwnedSlice(u8), Protocol) {
    if (!std.unicode.utf8ValidateSlice(defect.message)) return .{ .fail = .malformed_envelope };
    const size = std.math.add(usize, @sizeOf(u8), defect.message.len) catch return .{ .fail = .frame_too_large };
    if (size > max_payload_bytes) return .{ .fail = .frame_too_large };
    const bytes = allocator.alloc(u8, size) catch return .{ .die = outcomes.Defect.out_of_memory(diagnostics.allocation_failed) };
    bytes[0] = @backingInt(defect.kind);
    std.mem.copyForwards(u8, bytes[@sizeOf(u8)..], defect.message);
    return .{ .success = .{ .items = bytes, .allocator = allocator } };
}

/// Decode a defect payload using an explicit regional allocator (drawn from `R.memory`).
pub fn decode(allocator: std.mem.Allocator, bytes: []const u8) outcomes.Exit(RemoteDefect, Protocol) {
    if (bytes.len < @sizeOf(u8)) return .{ .fail = .malformed_envelope };
    const kind_info = @typeInfo(outcomes.Defect.Kind).@"enum";
    var known_kind = false;
    inline for (kind_info.field_values) |candidate| {
        if (candidate == bytes[0]) known_kind = true;
    }
    if (!known_kind) return .{ .fail = .malformed_envelope };
    const kind: outcomes.Defect.Kind = @fromBackingInt(@as(kind_info.tag_type, @intCast(bytes[0])));
    const text = bytes[@sizeOf(u8)..];
    if (!std.unicode.utf8ValidateSlice(text)) return .{ .fail = .malformed_envelope };
    const copied = allocator.dupe(u8, text) catch return .{ .die = outcomes.Defect.out_of_memory(diagnostics.allocation_failed) };
    return .{ .success = .{ .kind = kind, .diagnostic = .{ .items = copied, .allocator = allocator } } };
}
