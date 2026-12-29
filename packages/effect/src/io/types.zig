//! Core I/O domain identity, backend kind, capability bitfield, specification,
//! error set, and type-erased task job types.

const std = @import("std");
const mem_types = @import("../memory/types.zig");

/// Strongly-typed identifier for an I/O execution domain declared in an
/// `IoPlanSpec`. Constructed deterministically at comptime via `named`.
pub const IoDomainId = enum(u32) {
    _,

    /// Derives a deterministic `IoDomainId` from a comptime label using
    /// 32-bit FNV-1a hashing.
    pub fn named(comptime label: []const u8) IoDomainId {
        return comptime blk: {
            if (label.len == 0) {
                @compileError("IoDomainId.named requires a non-empty domain label");
            }
            var hash: u32 = 0x811c9dc5;
            for (label) |byte| {
                hash ^= @as(u32, byte);
                hash *%= 0x01000193;
            }
            break :blk @fromBackingInt(@intCast(hash));
        };
    }

    /// Returns the underlying integer discriminant of this domain identifier.
    pub fn raw(self: IoDomainId) u32 {
        return @backingInt(self);
    }
};

/// Concrete `std.Io` backend family backing an I/O domain.
pub const IoBackendKind = enum(u8) {
    evented,
    threaded,
    custom,
};

/// Comptime-checkable capability flags declared for an I/O domain.
pub const IoCapabilities = packed struct(u8) {
    evented: bool = false,
    threaded: bool = false,
    cpu_parallel: bool = false,
    blocking_safe: bool = false,
    deterministic: bool = false,
    control: bool = false,
    _reserved: u2 = 0,

    /// Returns whether this capability set advertises `cap`.
    pub fn supports(
        self: IoCapabilities,
        comptime cap: std.meta.FieldEnum(IoCapabilities),
    ) bool {
        if (cap == ._reserved) {
            @compileError("cannot query reserved capability bits on IoCapabilities");
        }
        return @field(self, @tagName(cap));
    }
};

/// Declarative specification of a single I/O domain in an `IoPlanSpec`.
pub const IoDomainSpec = struct {
    id: IoDomainId,
    kind: IoBackendKind,
    capabilities: IoCapabilities,
    region: mem_types.RegionId,
    maximum_owned: usize,
};

/// Error set returned by I/O topology preparation, task submission, and
/// cross-domain bridge operations.
pub const IoError = error{
    DomainUnavailable,
    CapacityExhausted,
    BackendInitFailed,
    Closed,
    InvalidConfiguration,
};

/// Type-erased unit of work submitted to an I/O domain.
pub const TaskJob = struct {
    data: *anyopaque,
    run: *const fn (*anyopaque) void,

    /// Invokes the underlying job callback with its context pointer.
    pub fn execute(self: TaskJob) void {
        self.run(self.data);
    }
};

test "IoDomainId.named is deterministic and distinct across labels" {
    const a = comptime IoDomainId.named("control");
    const b = comptime IoDomainId.named("control");
    const c = comptime IoDomainId.named("cpu");
    const d = comptime IoDomainId.named("blocking");

    try std.testing.expectEqual(a, b);
    try std.testing.expect(a != c);
    try std.testing.expect(a != d);
    try std.testing.expect(c != d);
    try std.testing.expectEqual(@as(u32, @backingInt(a)), a.raw());
}

test "IoCapabilities layout and supports helper" {
    try std.testing.expectEqual(@as(usize, 1), @sizeOf(IoCapabilities));
    const caps: IoCapabilities = .{
        .threaded = true,
        .cpu_parallel = true,
        .blocking_safe = true,
    };
    try std.testing.expect(!caps.supports(.evented));
    try std.testing.expect(caps.supports(.threaded));
    try std.testing.expect(caps.supports(.cpu_parallel));
    try std.testing.expect(caps.supports(.blocking_safe));
    try std.testing.expect(!caps.supports(.deterministic));
    try std.testing.expect(!caps.supports(.control));
}

test "TaskJob.execute invokes callback with context" {
    const Ctx = struct {
        value: usize = 0,
        fn run(ptr: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.value += 42;
        }
    };
    var ctx: Ctx = .{};
    const job: TaskJob = .{
        .data = @ptrCast(&ctx),
        .run = Ctx.run,
    };
    job.execute();
    try std.testing.expectEqual(@as(usize, 42), ctx.value);
}
