//! Invocation-local traversal state for structural codecs. Recursive Box
//! nodes account for depth; no thread-local or shared mutable schema state.
const std = @import("std");
const runtime_state = @import("../../runtime/state.zig");
const mem = @import("../../memory/memory.zig");
const run_arena = @import("../../memory/run_arena.zig");

/// Comptime assertion that `R` supplies sealed `memory: Memory` (and rejects legacy `R.allocator`).
pub fn requireMemoryEnvironment(comptime R: type, comptime context: []const u8) void {
    comptime {
        if (R == void or @typeInfo(R) != .@"struct") {
            @compileError(context ++ " requires a struct environment R");
        }
        if (@hasField(R, "allocator")) {
            @compileError(context ++ " rejects legacy R.allocator; pass sealed memory: Memory and work_region: RegionId");
        }
        if (!@hasField(R, "memory") or @FieldType(R, "memory") != mem.Memory) {
            @compileError(context ++ " requires sealed memory: Memory in R");
        }
    }
}

/// Extract the work-region `std.mem.Allocator` from an environment `R` (or `*const R` / `*R`).
/// Rejects legacy `R.allocator` at comptime via `runtime_state.services`.
pub fn workAllocator(env: anytype) ?std.mem.Allocator {
    const T = @TypeOf(env);
    const info = @typeInfo(T);
    if (info == .pointer and info.pointer.size == .one) {
        const R = info.pointer.child;
        return runtime_state.services(R, env).workAllocator();
    }
    return runtime_state.services(T, &env).workAllocator();
}

/// Extract a scratch `std.mem.Allocator` from an environment `R` (or `*const R` / `*R`).
/// Prefers `env.scratch` (`RunArenaPool.ScratchView` or `std.mem.Allocator`) when present,
/// falling back to `workAllocator(env)`.
pub fn scratchAllocator(env: anytype) ?std.mem.Allocator {
    const T = @TypeOf(env);
    const info = @typeInfo(T);
    if (info == .pointer and info.pointer.size == .one) {
        const R = info.pointer.child;
        if (@typeInfo(R) == .@"struct" and @hasField(R, "scratch")) {
            const S = @FieldType(R, "scratch");
            if (S == run_arena.ScratchView) return env.scratch.allocator();
            if (S == ?run_arena.ScratchView) {
                if (env.scratch) |view| return view.allocator();
            }
            if (S == std.mem.Allocator) return env.scratch;
        }
        return runtime_state.services(R, env).workAllocator();
    }
    if (@typeInfo(T) == .@"struct" and @hasField(T, "scratch")) {
        const S = @FieldType(T, "scratch");
        if (S == run_arena.ScratchView) return env.scratch.allocator();
        if (S == ?run_arena.ScratchView) {
            if (env.scratch) |view| return view.allocator();
        }
        if (S == std.mem.Allocator) return env.scratch;
    }
    return runtime_state.services(T, &env).workAllocator();
}

/// Decoder traversal state and resource counters for structural schemas.
pub const DecodeState = struct {
    depth: usize = 0,
    maximum_depth: ?usize = null,
    maximum_issues: ?usize = null,

    /// Enter a structural node while tracking recursion and depth.
    /// Parameters:
    /// - `self: *DecodeState`: Mutable borrowed receiver; this method may change or invalidate its state, as specified in the operation contract.
    /// - `max_depth: usize`: Maximum nesting depth accepted by the parser.
    /// Returns (`bool`): `true` after incrementing depth below `max_depth`; `false` without entering at the bound.
    pub fn enter(self: *DecodeState, max_depth: usize) bool {
        if (self.depth >= @min(max_depth, self.maximum_depth orelse max_depth)) return false;
        self.depth += 1;
        return true;
    }

    /// Leave the current structural node and release traversal state.
    /// Parameters:
    /// - `self: *DecodeState`: Mutable borrowed receiver; this method may change or invalidate its state, as specified in the operation contract.
    /// Returns (`void`): no value.
    pub fn leave(self: *DecodeState) void {
        self.depth -= 1;
    }
};

/// Encoder traversal state and resource counters for structural schemas.
pub const EncodeState = struct {
    scratch: std.mem.Allocator,
    depth: usize = 0,
    maximum_depth: ?usize = null,

    /// Enter a structural node while tracking recursion and depth.
    /// Parameters:
    /// - `self: *EncodeState`: Mutable borrowed receiver; this method may change or invalidate its state, as specified in the operation contract.
    /// - `max_depth: usize`: Maximum nesting depth accepted by the parser.
    /// Returns (`bool`): `true` after incrementing depth below `max_depth`; `false` without entering at the bound.
    pub fn enter(self: *EncodeState, max_depth: usize) bool {
        if (self.depth >= @min(max_depth, self.maximum_depth orelse max_depth)) return false;
        self.depth += 1;
        return true;
    }

    /// Leave the current structural node and release traversal state.
    /// Parameters:
    /// - `self: *EncodeState`: Mutable borrowed receiver; this method may change or invalidate its state, as specified in the operation contract.
    /// Returns (`void`): no value.
    pub fn leave(self: *EncodeState) void {
        self.depth -= 1;
    }
};

/// Tracks temporary allocations routed through a consumer-supplied scratch
/// allocator so internal `std.json.Value` trees are freed on exit, failure,
/// or OOM without touching borrowed strings or caller-owned extension maps.
pub const TrackedScratch = struct {
    const Header = struct {
        prev: ?*Header,
        next: ?*Header,
        total_len: usize,
        payload_offset: usize,
        alloc_align: std.mem.Alignment,
    };

    backing: std.mem.Allocator,
    head: ?*Header = null,

    pub fn init(backing: std.mem.Allocator) TrackedScratch {
        return .{ .backing = backing };
    }

    pub fn allocator(self: *TrackedScratch) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    pub fn deinit(self: *TrackedScratch) void {
        var cur = self.head;
        self.head = null;
        while (cur) |header| {
            const next = header.next;
            const base_addr = @intFromPtr(header) + @sizeOf(Header) - header.payload_offset;
            const base_ptr: [*]u8 = @ptrFromInt(base_addr);
            self.backing.rawFree(base_ptr[0..header.total_len], header.alloc_align, @returnAddress());
            cur = next;
        }
    }

    fn headerFromPayload(payload_ptr: [*]u8) *Header {
        return @ptrFromInt(@intFromPtr(payload_ptr) - @sizeOf(Header));
    }

    fn allocFn(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *TrackedScratch = @ptrCast(@alignCast(ctx));
        const header_align = comptime std.mem.Alignment.fromByteUnits(@alignOf(Header));
        const alloc_align = alignment.max(header_align);
        const payload_offset = std.mem.alignForward(usize, @sizeOf(Header), alloc_align.toByteUnits());
        const total_len = std.math.add(usize, payload_offset, len) catch return null;
        const raw = self.backing.rawAlloc(total_len, alloc_align, ret_addr) orelse return null;
        const payload_ptr = raw + payload_offset;
        const header = headerFromPayload(payload_ptr);
        header.* = .{
            .prev = null,
            .next = self.head,
            .total_len = total_len,
            .payload_offset = payload_offset,
            .alloc_align = alloc_align,
        };
        if (self.head) |first| first.prev = header;
        self.head = header;
        return payload_ptr;
    }

    fn resizeFn(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) bool {
        return false;
    }

    fn remapFn(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) ?[*]u8 {
        return null;
    }

    fn freeFn(ctx: *anyopaque, buf: []u8, _: std.mem.Alignment, ret_addr: usize) void {
        const self: *TrackedScratch = @ptrCast(@alignCast(ctx));
        const header = headerFromPayload(buf.ptr);
        if (header.prev) |prev| {
            prev.next = header.next;
        } else {
            self.head = header.next;
        }
        if (header.next) |next| next.prev = header.prev;
        const base_ptr: [*]u8 = @ptrFromInt(@intFromPtr(buf.ptr) - header.payload_offset);
        self.backing.rawFree(base_ptr[0..header.total_len], header.alloc_align, ret_addr);
    }

    const vtable: std.mem.Allocator.VTable = .{
        .alloc = allocFn,
        .resize = resizeFn,
        .remap = remapFn,
        .free = freeFn,
    };
};
