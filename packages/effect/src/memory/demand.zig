const std = @import("std");
const types = @import("types.zig");
const storage = @import("storage.zig");

pub const AllocationSpec = types.AllocationSpec;

/// Exact single-source byte calculator for a partition holding `specs`, optionally
/// including the control header (`Header` + `PartitionState[partition_count]`).
///
/// Mirrors `storage.initBorrowed` and `storage.RegionAllocator` with zero magic numbers
/// or arbitrary cushions. Every byte is mathematically derived from type sizes,
/// alignments, and free-list block granularity.
pub fn exactPartitionBytes(
    comptime block_align: usize,
    comptime alloc_header_size: usize,
    comptime alloc_header_align: usize,
    comptime free_block_size: usize,
    comptime include_control_header_bytes: usize,
    comptime partition_count: usize,
    comptime partition_state_size: usize,
    comptime partition_state_align: usize,
    comptime specs: []const AllocationSpec,
) usize {
    comptime {
        if (!std.math.isPowerOfTwo(block_align)) {
            @compileError("exactPartitionBytes: block_align must be a power of two");
        }
        if (!std.math.isPowerOfTwo(alloc_header_align)) {
            @compileError("exactPartitionBytes: alloc_header_align must be a power of two");
        }
        if (!std.math.isPowerOfTwo(partition_state_align)) {
            @compileError("exactPartitionBytes: partition_state_align must be a power of two");
        }

        var total: usize = 0;

        if (include_control_header_bytes > 0) {
            const parts_offset = std.mem.alignForward(usize, include_control_header_bytes, partition_state_align);
            const states_bytes = std.math.mul(usize, partition_count, partition_state_size) catch {
                @compileError("exactPartitionBytes: partition state array size overflow");
            };
            const header_raw = std.math.add(usize, parts_offset, states_bytes) catch {
                @compileError("exactPartitionBytes: control header size overflow");
            };
            total = std.mem.alignForward(usize, header_raw, block_align);
        }

        const header_stride = std.mem.alignForward(usize, alloc_header_size, alloc_header_align);
        const min_block = std.mem.alignForward(usize, free_block_size, block_align);

        for (specs) |spec| {
            if (!std.math.isPowerOfTwo(spec.alignment)) {
                @compileError("exactPartitionBytes: AllocationSpec.alignment must be a power of two");
            }
            if (spec.count == 0) continue;

            const eff_align = @max(spec.alignment, alloc_header_align);
            const align_pad = if (eff_align > block_align) eff_align - block_align else 0;

            const with_header = std.math.add(usize, align_pad, header_stride) catch {
                @compileError("exactPartitionBytes: allocation header overhead overflow");
            };
            const per_alloc_raw = std.math.add(usize, with_header, spec.size) catch {
                @compileError("exactPartitionBytes: allocation size overflow");
            };
            const per_alloc = @max(std.mem.alignForward(usize, per_alloc_raw, block_align), min_block);

            const spec_total = std.math.mul(usize, per_alloc, spec.count) catch {
                @compileError("exactPartitionBytes: spec count multiplication overflow");
            };
            total = std.math.add(usize, total, spec_total) catch {
                @compileError("exactPartitionBytes: total partition bytes overflow");
            };
        }

        return std.mem.alignForward(usize, total, block_align);
    }
}

/// Computes the exact byte budget for a partition using the live layout constants
/// from `storage.zig`.
pub fn partitionBytes(
    comptime include_header: bool,
    comptime partition_count: usize,
    comptime specs: []const AllocationSpec,
) usize {
    return comptime exactPartitionBytes(
        storage.BLOCK_ALIGN,
        @sizeOf(storage.AllocationHeader),
        @alignOf(storage.AllocationHeader),
        @sizeOf(storage.FreeBlock),
        if (include_header) @sizeOf(storage.Header) else 0,
        partition_count,
        @sizeOf(storage.PartitionState),
        @alignOf(storage.PartitionState),
        specs,
    );
}

/// Sums an array of comptime byte counts with overflow checking.
pub fn sumBytes(comptime values: []const usize) usize {
    comptime {
        var acc: usize = 0;
        for (values) |v| {
            acc = std.math.add(usize, acc, v) catch {
                @compileError("sumBytes: arithmetic overflow");
            };
        }
        return acc;
    }
}

test "exactPartitionBytes computes zero for empty non-header partition" {
    const bytes = comptime exactPartitionBytes(8, 24, 8, 16, 0, 2, 80, 8, &.{});
    try std.testing.expectEqual(@as(usize, 0), bytes);
}

test "exactPartitionBytes matches exact single and aligned allocation math" {
    const basic = comptime exactPartitionBytes(
        8,
        24,
        8,
        16,
        0,
        1,
        80,
        8,
        &.{.{ .size = 64, .alignment = 8, .count = 2 }},
    );
    // Each alloc: 0 pad + 24 header + 64 payload = 88 -> x2 = 176
    try std.testing.expectEqual(@as(usize, 176), basic);

    const overaligned = comptime exactPartitionBytes(
        8,
        24,
        8,
        16,
        0,
        1,
        80,
        8,
        &.{.{ .size = 64, .alignment = 64, .count = 1 }},
    );
    // Worst-case pad: 64 - 8 = 56, + 24 header + 64 payload = 144
    try std.testing.expectEqual(@as(usize, 144), overaligned);
}

test "partitionBytes includes exact storage control header when requested" {
    const header_only = comptime partitionBytes(true, 3, &.{});
    const parts_offset = std.mem.alignForward(usize, @sizeOf(storage.Header), @alignOf(storage.PartitionState));
    const expected = std.mem.alignForward(
        usize,
        parts_offset + 3 * @sizeOf(storage.PartitionState),
        storage.BLOCK_ALIGN,
    );
    try std.testing.expectEqual(expected, header_only);

    const combined = comptime sumBytes(&.{
        header_only,
        partitionBytes(false, 3, &.{AllocationSpec.of(u64, 4)}),
    });
    try std.testing.expect(combined > header_only);
}
