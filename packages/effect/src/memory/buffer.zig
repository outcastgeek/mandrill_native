//! Fixed-capacity byte and UTF-8 text buffers backed by a SlotPool and a single contiguous slab.
//! Zero secondary allocations occur during checkout, append, format, slice, or share operations.
const std = @import("std");
const types = @import("types.zig");
const pool = @import("pool.zig");

/// Checked formatting error distinguishing buffer overflow, formatter failure, and UTF-8 violation.
pub const TextFormatError = error{
    CapacityExceeded,
    FormatFailed,
    InvalidUtf8Boundary,
};

/// Fixed-capacity initialized byte prefix backed by a slice of a pre-allocated slab.
/// Append checks capacity before copying and never grows or allocates.
pub const Buffer = struct {
    backing: []u8,
    length: usize,

    /// Combined slab payload requirement for `count` buffers of `cap` bytes each.
    pub fn storageSpec(count: usize, cap: usize) types.MemoryError!types.AllocationSpec {
        const slab_bytes = std.math.mul(usize, count, cap) catch return error.ArithmeticOverflow;
        return .{
            .size = slab_bytes,
            .alignment = @alignOf(u8),
            .count = 1,
        };
    }

    pub fn initSlice(backing: []u8) Buffer {
        return .{
            .backing = backing,
            .length = 0,
        };
    }

    pub fn len(self: *const Buffer) usize {
        return self.length;
    }

    pub fn isEmpty(self: *const Buffer) bool {
        return self.length == 0;
    }

    pub fn capacity(self: *const Buffer) usize {
        return self.backing.len;
    }

    pub fn asSlice(self: *const Buffer) []const u8 {
        return self.backing[0..self.length];
    }

    pub fn asMutableSlice(self: *Buffer) []u8 {
        return self.backing[0..self.length];
    }

    pub fn clear(self: *Buffer) void {
        self.length = 0;
    }

    /// Reset visible length and zero the full backing slice (for sensitive data).
    pub fn clearZeroed(self: *Buffer) void {
        @memset(self.backing, 0);
        self.length = 0;
    }

    /// Append all of `bytes` or fail with `error.ValueTooLarge` leaving existing bytes untouched.
    pub fn append(self: *Buffer, bytes: []const u8) types.MemoryError!void {
        const end = std.math.add(usize, self.length, bytes.len) catch return error.ArithmeticOverflow;
        if (end > self.backing.len) return error.ValueTooLarge;
        @memcpy(self.backing[self.length..end], bytes);
        self.length = end;
    }

    /// Shorten the visible prefix to at most `new_len` bytes without growing.
    pub fn truncate(self: *Buffer, new_len: usize) void {
        self.length = @min(self.length, new_len);
    }
};

/// Exclusive lease retaining a prepared `Buffer` slot.
pub const BufferLease = struct {
    pub const effect_output_owner_witness = true;
    pub const effect_owned_payload = true;

    lease: ?pool.SlotPool(Buffer).Lease,

    pub fn asSlice(self: *const BufferLease) []const u8 {
        return self.lease.?.valueConstPtr().asSlice();
    }

    pub fn asMutableSlice(self: *BufferLease) []u8 {
        return self.lease.?.valuePtr().asMutableSlice();
    }

    pub fn append(self: *BufferLease, bytes: []const u8) types.MemoryError!void {
        return self.lease.?.valuePtr().append(bytes);
    }

    pub fn clear(self: *BufferLease) void {
        self.lease.?.valuePtr().clear();
    }

    pub fn len(self: *const BufferLease) usize {
        return self.lease.?.valueConstPtr().len();
    }

    pub fn capacity(self: *const BufferLease) usize {
        return self.lease.?.valueConstPtr().capacity();
    }

    /// Consume this exclusive lease and transition it into an immutable reference-counted `BufferView`.
    /// Zero allocations occur; the underlying slot remains checked out until all views release.
    pub fn share(self: *BufferLease) BufferView {
        var owned = self.lease.?;
        self.lease = null;
        const end = owned.valueConstPtr().len();
        const shared = owned.share();
        return .{
            .owner = shared,
            .start = 0,
            .end = end,
        };
    }

    /// Return the buffer slot to its pool. Idempotent.
    pub fn release(self: *BufferLease) void {
        if (self.lease) |*owned| {
            owned.release();
            self.lease = null;
        }
    }
};

/// Retained immutable slice view backed by a reference-counted `SharedSlot(Buffer)`.
/// Every sub-slice retains the complete owning slot so backing cannot be reused prematurely.
pub const BufferView = struct {
    pub const effect_output_owner_witness = true;
    pub const effect_owned_payload = true;

    owner: ?pool.SharedSlot(Buffer),
    start: usize,
    end: usize,

    pub fn asSlice(self: *const BufferView) []const u8 {
        const buf = self.owner.?.valueConstPtr();
        return buf.backing[self.start..self.end];
    }

    /// Return a sub-view covering `[start..end]` relative to this view, retaining the same slot owner.
    pub fn slice(self: *const BufferView, start: usize, end: usize) types.MemoryError!BufferView {
        const current_len = self.end - self.start;
        if (start > end or end > current_len) return error.InvalidRange;
        const owner = self.owner orelse return error.Closed;
        const cloned = try owner.tryClone();
        return .{
            .owner = cloned,
            .start = self.start + start,
            .end = self.start + end,
        };
    }

    /// Retain another counted view over the same byte range without allocating.
    pub fn tryClone(self: *const BufferView) types.MemoryError!BufferView {
        const owner = self.owner orelse return error.Closed;
        const cloned = try owner.tryClone();
        return .{
            .owner = cloned,
            .start = self.start,
            .end = self.end,
        };
    }

    /// Release this view's reference to the backing slot. Idempotent.
    pub fn release(self: *BufferView) void {
        if (self.owner) |*owned| {
            owned.release();
            self.owner = null;
        }
    }
};

/// Fixed-capacity UTF-8 text buffer. Only validated UTF-8 enters visible storage;
/// failed appends or formatting transactions leave the previous length unchanged.
pub const Text = struct {
    bytes: Buffer,

    /// Combined slab payload requirement for `count` text buffers of `cap` bytes each.
    pub fn storageSpec(count: usize, cap: usize) types.MemoryError!types.AllocationSpec {
        return Buffer.storageSpec(count, cap);
    }

    pub fn initSlice(backing: []u8) Text {
        return .{
            .bytes = Buffer.initSlice(backing),
        };
    }

    pub fn len(self: *const Text) usize {
        return self.bytes.len();
    }

    pub fn isEmpty(self: *const Text) bool {
        return self.bytes.isEmpty();
    }

    pub fn capacity(self: *const Text) usize {
        return self.bytes.capacity();
    }

    pub fn asStr(self: *const Text) []const u8 {
        return self.bytes.asSlice();
    }

    pub fn clear(self: *Text) void {
        self.bytes.clear();
    }

    /// Validate UTF-8 and append `s`, or return an error leaving existing text unchanged.
    pub fn appendStr(self: *Text, s: []const u8) types.MemoryError!void {
        if (!std.unicode.utf8ValidateSlice(s)) return error.InvalidUtf8Boundary;
        return self.bytes.append(s);
    }

    /// Transactional checked format append. Preserves the previous visible length
    /// on overflow, formatter failure, or invalid UTF-8 output.
    pub fn writeFmt(self: *Text, comptime fmt: []const u8, args: anytype) TextFormatError!void {
        const original_len = self.bytes.length;
        errdefer self.bytes.length = original_len;

        const spare = self.bytes.backing[original_len..];
        const written = std.fmt.bufPrint(spare, fmt, args) catch |err| switch (err) {
            error.NoSpaceLeft => return error.CapacityExceeded,
        };
        if (!std.unicode.utf8ValidateSlice(written)) {
            return error.InvalidUtf8Boundary;
        }
        self.bytes.length = original_len + written.len;
    }

    /// Shorten visible text to at most `max_bytes` bytes, rejecting splits inside a UTF-8 code point.
    pub fn truncateUtf8(self: *Text, max_bytes: usize) types.MemoryError!void {
        const end = @min(max_bytes, self.bytes.length);
        if (end < self.bytes.length and (self.bytes.backing[end] & 0b1100_0000) == 0b1000_0000) {
            return error.InvalidUtf8Boundary;
        }
        self.bytes.length = end;
    }
};

/// Exclusive lease retaining a prepared UTF-8 `Text` slot.
pub const TextLease = struct {
    pub const effect_output_owner_witness = true;
    pub const effect_owned_payload = true;

    lease: ?pool.SlotPool(Text).Lease,

    pub fn asStr(self: *const TextLease) []const u8 {
        return self.lease.?.valueConstPtr().asStr();
    }

    pub fn appendStr(self: *TextLease, s: []const u8) types.MemoryError!void {
        return self.lease.?.valuePtr().appendStr(s);
    }

    pub fn writeFmt(self: *TextLease, comptime fmt: []const u8, args: anytype) TextFormatError!void {
        return self.lease.?.valuePtr().writeFmt(fmt, args);
    }

    pub fn clear(self: *TextLease) void {
        self.lease.?.valuePtr().clear();
    }

    pub fn truncateUtf8(self: *TextLease, max_bytes: usize) types.MemoryError!void {
        return self.lease.?.valuePtr().truncateUtf8(max_bytes);
    }

    pub fn len(self: *const TextLease) usize {
        return self.lease.?.valueConstPtr().len();
    }

    pub fn capacity(self: *const TextLease) usize {
        return self.lease.?.valueConstPtr().capacity();
    }

    /// Return the text slot to its pool. Idempotent.
    pub fn release(self: *TextLease) void {
        if (self.lease) |*owned| {
            owned.release();
            self.lease = null;
        }
    }
};

/// Pre-allocated pool of fixed-capacity byte buffers over a single contiguous byte slab.
pub const BufferPool = struct {
    slots: pool.SlotPool(Buffer),
    slab: []u8,
    cap: usize,
    alloc_owner: std.mem.Allocator,

    pub fn checkout(self: BufferPool) types.MemoryError!BufferLease {
        const lease = try self.slots.tryCheckout();
        lease.valuePtr().clear();
        return .{ .lease = lease };
    }

    pub fn tryCheckout(self: BufferPool) types.MemoryError!BufferLease {
        return self.checkout();
    }

    pub fn usage(self: *const BufferPool) pool.SlotPoolUsage {
        return self.slots.usage();
    }

    pub fn close(self: *BufferPool) void {
        self.slots.close();
    }

    pub fn deinit(self: *BufferPool) void {
        self.slots.deinit(self.alloc_owner, null);
        if (self.slab.len > 0) {
            self.alloc_owner.free(self.slab);
            self.slab = &.{};
        }
    }
};

/// Pre-allocated pool of fixed-capacity UTF-8 text buffers over a single contiguous byte slab.
pub const TextPool = struct {
    slots: pool.SlotPool(Text),
    slab: []u8,
    cap: usize,
    alloc_owner: std.mem.Allocator,

    pub fn checkout(self: TextPool) types.MemoryError!TextLease {
        const lease = try self.slots.tryCheckout();
        lease.valuePtr().clear();
        return .{ .lease = lease };
    }

    pub fn tryCheckout(self: TextPool) types.MemoryError!TextLease {
        return self.checkout();
    }

    pub fn usage(self: *const TextPool) pool.SlotPoolUsage {
        return self.slots.usage();
    }

    pub fn close(self: *TextPool) void {
        self.slots.close();
    }

    pub fn deinit(self: *TextPool) void {
        self.slots.deinit(self.alloc_owner, null);
        if (self.slab.len > 0) {
            self.alloc_owner.free(self.slab);
            self.slab = &.{};
        }
    }
};

/// Prepare `count` fixed-capacity `Buffer`s backed by one `SlotPool` and one contiguous slab.
/// Zero secondary allocations occur after preparation.
pub fn prepareBuffers(alloc: std.mem.Allocator, count: usize, cap: usize) types.MemoryError!BufferPool {
    const spec = try Buffer.storageSpec(count, cap);
    const slab = if (spec.size == 0)
        @as([]u8, &.{})
    else
        alloc.alloc(u8, spec.size) catch return error.Exhausted;
    errdefer if (slab.len > 0) alloc.free(slab);
    if (slab.len > 0) @memset(slab, 0);

    const InitCtx = struct {
        slab: []u8,
        cap: usize,

        fn make(ctx: @This(), idx: usize) types.MemoryError!Buffer {
            if (ctx.cap == 0) return Buffer.initSlice(&.{});
            const start = std.math.mul(usize, idx, ctx.cap) catch return error.ArithmeticOverflow;
            const end = std.math.add(usize, start, ctx.cap) catch return error.ArithmeticOverflow;
            if (end > ctx.slab.len) return error.InvalidRange;
            return Buffer.initSlice(ctx.slab[start..end]);
        }
    };

    const slots = try pool.SlotPool(Buffer).prepare(
        alloc,
        count,
        InitCtx{ .slab = slab, .cap = cap },
        InitCtx.make,
    );

    return .{
        .slots = slots,
        .slab = slab,
        .cap = cap,
        .alloc_owner = alloc,
    };
}

/// Prepare `count` fixed-capacity UTF-8 `Text` buffers backed by one `SlotPool` and one contiguous slab.
/// Zero secondary allocations occur after preparation.
pub fn prepareTexts(alloc: std.mem.Allocator, count: usize, cap: usize) types.MemoryError!TextPool {
    const spec = try Text.storageSpec(count, cap);
    const slab = if (spec.size == 0)
        @as([]u8, &.{})
    else
        alloc.alloc(u8, spec.size) catch return error.Exhausted;
    errdefer if (slab.len > 0) alloc.free(slab);
    if (slab.len > 0) @memset(slab, 0);

    const InitCtx = struct {
        slab: []u8,
        cap: usize,

        fn make(ctx: @This(), idx: usize) types.MemoryError!Text {
            if (ctx.cap == 0) return Text.initSlice(&.{});
            const start = std.math.mul(usize, idx, ctx.cap) catch return error.ArithmeticOverflow;
            const end = std.math.add(usize, start, ctx.cap) catch return error.ArithmeticOverflow;
            if (end > ctx.slab.len) return error.InvalidRange;
            return Text.initSlice(ctx.slab[start..end]);
        }
    };

    const slots = try pool.SlotPool(Text).prepare(
        alloc,
        count,
        InitCtx{ .slab = slab, .cap = cap },
        InitCtx.make,
    );

    return .{
        .slots = slots,
        .slab = slab,
        .cap = cap,
        .alloc_owner = alloc,
    };
}

test "Buffer append clear and overflow preserve state" {
    var backing: [8]u8 = undefined;
    var buf = Buffer.initSlice(&backing);
    try buf.append("hello");
    try std.testing.expectEqualStrings("hello", buf.asSlice());
    try std.testing.expectError(error.ValueTooLarge, buf.append("world"));
    try std.testing.expectEqualStrings("hello", buf.asSlice());
    buf.clearZeroed();
    try std.testing.expectEqual(@as(usize, 0), buf.len());
    try std.testing.expectEqual(@as(u8, 0), backing[0]);
}

test "Text writeFmt preserves previous length on overflow and truncateUtf8 rejects mid-codepoint" {
    var backing: [12]u8 = undefined;
    var txt = Text.initSlice(&backing);
    try txt.appendStr("ok:");
    // 2-byte UTF-8 character 'é' (0xC3 0xA9)
    try txt.appendStr("\xc3\xa9");
    try std.testing.expectEqual(@as(usize, 5), txt.len());
    try std.testing.expectError(error.InvalidUtf8Boundary, txt.truncateUtf8(4));
    try std.testing.expectEqual(@as(usize, 5), txt.len());
    try std.testing.expectError(error.CapacityExceeded, txt.writeFmt("-{s}", .{"1234567890"}));
    try std.testing.expectEqual(@as(usize, 5), txt.len());
    try txt.writeFmt("-{d}", .{42});
    try std.testing.expectEqualStrings("ok:\xc3\xa9-42", txt.asStr());
    try txt.truncateUtf8(3);
    try std.testing.expectEqualStrings("ok:", txt.asStr());
}
