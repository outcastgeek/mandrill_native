//! Core typed outcome, ownership, escapability, and finalization primitives.
//!
//! `requireEscapable` rejects raw pointers, raw slices, and untagged unions at
//! comptime so arena-borrowed views can never escape through an effect's root
//! success (`A`) or error (`E`) channel. Only pointer-free values and types
//! declaring `pub const effect_output_owner_witness = true;` are admitted.

const std = @import("std");
const mem_types = @import("../memory/types.zig");

/// Combined error set returned by payload cloning operations.
pub const CloneError = mem_types.MemoryError || std.mem.Allocator.Error;

/// Unrecoverable defect value captured on the die channel.
pub const Defect = struct {
    pub const Kind = enum(u8) {
        explicit,
        out_of_memory,
        cleanup_overflow,
        native_failure,
        provider_unavailable,
        invalid_configuration,
    };

    kind: Kind,
    message: []const u8,

    pub fn init(kind: Kind, message: []const u8) Defect {
        return .{
            .kind = kind,
            .message = message,
        };
    }

    pub fn out_of_memory(message: []const u8) Defect {
        return .{
            .kind = .out_of_memory,
            .message = message,
        };
    }

    pub fn cleanup_overflow(message: []const u8) Defect {
        return .{
            .kind = .cleanup_overflow,
            .message = message,
        };
    }
};

/// Returns whether values of type `T` own resources that require `discardPayload`
/// or `clonePayload` semantics.
pub fn ownsPayload(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct" => |info| blk: {
            if (@hasDecl(T, "effect_owned_payload")) {
                break :blk T.effect_owned_payload;
            }
            inline for (info.field_types, info.field_attrs) |F, attrs| {
                if (!attrs.@"comptime" and ownsPayload(F)) {
                    break :blk true;
                }
            }
            break :blk false;
        },
        .@"union" => |info| blk: {
            if (@hasDecl(T, "effect_owned_payload")) {
                break :blk T.effect_owned_payload;
            }
            inline for (info.field_types) |F| {
                if (ownsPayload(F)) {
                    break :blk true;
                }
            }
            break :blk false;
        },
        .@"enum" => blk: {
            if (@hasDecl(T, "effect_owned_payload")) {
                break :blk T.effect_owned_payload;
            }
            break :blk false;
        },
        .optional => |info| ownsPayload(info.child),
        .array => |info| ownsPayload(info.child),
        .error_union => |info| ownsPayload(info.payload),
        else => false,
    };
}

/// Comptime assertion requiring that `T` declares or contains an owned payload.
pub fn requireOwned(comptime T: type) void {
    comptime {
        if (!ownsPayload(T)) {
            @compileError("expected owned payload type, found non-owning type: " ++ @typeName(T));
        }
    }
}

/// Recursively releases owned resources inside `ptr.*`, if any.
pub fn discardPayload(ptr: anytype) void {
    const PtrType = @TypeOf(ptr);
    const ptr_info = @typeInfo(PtrType);
    if (ptr_info != .pointer or ptr_info.pointer.size != .one) {
        @compileError("discardPayload expects a single-item mutable pointer, got " ++ @typeName(PtrType));
    }
    const T = ptr_info.pointer.child;
    if (!comptime ownsPayload(T)) return;

    switch (@typeInfo(T)) {
        .@"struct", .@"union", .@"enum" => {
            if (@hasDecl(T, "deinit")) {
                ptr.deinit();
                return;
            }
            if (@hasDecl(T, "release")) {
                ptr.release();
                return;
            }
            switch (@typeInfo(T)) {
                .@"struct" => |info| {
                    inline for (0..info.field_names.len) |index| {
                        const i = info.field_names.len - index - 1;
                        const name = info.field_names[i];
                        const F = info.field_types[i];
                        const attrs = info.field_attrs[i];
                        if (!attrs.@"comptime" and comptime ownsPayload(F)) {
                            discardPayload(&@field(ptr.*, name));
                        }
                    }
                },
                .@"union" => |info| {
                    if (info.tag_type == null) {
                        @compileError("cannot discard owned payload in untagged union " ++ @typeName(T));
                    }
                    switch (ptr.*) {
                        inline else => |*active| {
                            if (comptime ownsPayload(@TypeOf(active.*))) {
                                discardPayload(active);
                            }
                        },
                    }
                },
                else => {},
            }
        },
        .optional => {
            if (ptr.*) |*inner| {
                discardPayload(inner);
                ptr.* = null;
            }
        },
        .array => {
            for (ptr.*) |*elem| {
                discardPayload(elem);
            }
        },
        .error_union => {
            if (ptr.*) |*ok_val| {
                discardPayload(ok_val);
            } else |_| {}
        },
        else => {},
    }
}

/// Recursively clones `val`, preserving ownership invariants with full rollback on error.
pub fn clonePayload(val: anytype) CloneError!@TypeOf(val) {
    const T = @TypeOf(val);
    if (!comptime ownsPayload(T)) return val;

    switch (@typeInfo(T)) {
        .@"struct", .@"union", .@"enum" => {
            if (@hasDecl(T, "clone")) {
                const raw = val.clone();
                return switch (@typeInfo(@TypeOf(raw))) {
                    .error_union => try raw,
                    else => raw,
                };
            }
            if (@hasDecl(T, "tryClone")) {
                const raw = val.tryClone();
                return switch (@typeInfo(@TypeOf(raw))) {
                    .error_union => try raw,
                    else => raw,
                };
            }
            switch (@typeInfo(T)) {
                .@"struct" => |info| {
                    var result: T = undefined;
                    inline for (info.field_names, info.field_attrs, 0..) |name, attrs, idx| {
                        if (!attrs.@"comptime") {
                            errdefer {
                                inline for (info.field_names, info.field_types, info.field_attrs, 0..) |prev_name, prev_F, prev_attrs, prev_idx| {
                                    if (prev_idx < idx and !prev_attrs.@"comptime" and comptime ownsPayload(prev_F)) {
                                        discardPayload(&@field(result, prev_name));
                                    }
                                }
                            }
                            @field(result, name) = try clonePayload(@field(val, name));
                        }
                    }
                    return result;
                },
                .@"union" => |info| {
                    if (info.tag_type == null) {
                        @compileError("cannot clone owned payload in untagged union " ++ @typeName(T));
                    }
                    switch (val) {
                        inline else => |active, tag| {
                            const cloned = try clonePayload(active);
                            return @unionInit(T, @tagName(tag), cloned);
                        },
                    }
                },
                else => return val,
            }
        },
        .optional => {
            if (val) |inner| {
                return try clonePayload(inner);
            }
            return null;
        },
        .array => |info| {
            var result: T = undefined;
            var initialized: usize = 0;
            errdefer {
                var j: usize = 0;
                while (j < initialized) : (j += 1) {
                    discardPayload(&result[j]);
                }
            }
            var i: usize = 0;
            while (i < info.len) : (i += 1) {
                result[i] = try clonePayload(val[i]);
                initialized = i + 1;
            }
            return result;
        },
        .error_union => {
            if (val) |ok_val| {
                return try clonePayload(ok_val);
            } else |err| {
                return err;
            }
        },
        else => return val,
    }
}

/// Comptime gate enforcing that type `T` may safely escape an effect's root
/// `channel` (e.g., `"success"` or `"error"`).
///
/// Permits pointer-free values and types declaring
/// `pub const effect_output_owner_witness = true;`.
/// Rejects raw pointers (`*T`, `[*]T`, `[*:0]T`), raw slices (`[]T`), and
/// untagged unions at compile time.
pub fn requireEscapable(comptime T: type, comptime channel: []const u8) void {
    comptime {
        requireEscapableInner(T, channel);
    }
}

fn requireEscapableInner(comptime T: type, comptime channel: []const u8) void {
    switch (@typeInfo(T)) {
        .void,
        .noreturn,
        .bool,
        .int,
        .float,
        .comptime_int,
        .comptime_float,
        .@"enum",
        .error_set,
        .vector,
        .null,
        .undefined,
        => {},
        .array => |info| requireEscapableInner(info.child, channel),
        .optional => |info| requireEscapableInner(info.child, channel),
        .error_union => |info| requireEscapableInner(info.payload, channel),
        .@"struct" => |info| {
            if (@hasDecl(T, "effect_output_owner_witness") and T.effect_output_owner_witness) {
                return;
            }
            for (info.field_types, info.field_attrs) |F, attrs| {
                if (!attrs.@"comptime") {
                    requireEscapableInner(F, channel);
                }
            }
        },
        .@"union" => |info| {
            if (@hasDecl(T, "effect_output_owner_witness") and T.effect_output_owner_witness) {
                return;
            }
            if (info.tag_type == null) {
                @compileError(
                    "non-escapable untagged union " ++ @typeName(T) ++ " on effect " ++ channel ++ " channel",
                );
            }
            for (info.field_types) |F| {
                requireEscapableInner(F, channel);
            }
        },
        .pointer => {
            @compileError(
                "non-escapable raw pointer or slice " ++ @typeName(T) ++ " on effect " ++ channel ++ " channel; wrap in an escapable owner witness (TextLease, BufferLease, BufferView, SlotPool.Lease, SharedSlot, RegionalOwner, OwnedSlice, or LeasedRunResult)",
            );
        },
        else => {
            @compileError(
                "non-escapable type " ++ @typeName(T) ++ " on effect " ++ channel ++ " channel",
            );
        },
    }
}

/// Owned heap-allocated slice carrying its backing `std.mem.Allocator` and an
/// escapable output owner witness.
pub fn OwnedSlice(comptime T: type) type {
    return struct {
        const Self = @This();

        pub const effect_output_owner_witness = true;
        pub const effect_owned_payload = true;

        items: []T,
        allocator: std.mem.Allocator,

        pub fn init(allocator: std.mem.Allocator, items: []T) Self {
            return .{
                .items = items,
                .allocator = allocator,
            };
        }

        pub fn empty(allocator: std.mem.Allocator) Self {
            return .{
                .items = &.{},
                .allocator = allocator,
            };
        }

        pub fn asSlice(self: Self) []const T {
            return self.items;
        }

        pub fn deinit(self: *Self) void {
            if (self.items.len > 0) {
                if (comptime ownsPayload(T)) {
                    for (self.items) |*item| {
                        discardPayload(item);
                    }
                }
                self.allocator.free(self.items);
                self.items = &.{};
            }
        }

        pub fn clone(self: Self) CloneError!Self {
            if (self.items.len == 0) {
                return .{
                    .items = &.{},
                    .allocator = self.allocator,
                };
            }
            const copy = try self.allocator.alloc(T, self.items.len);
            var initialized: usize = 0;
            errdefer {
                if (comptime ownsPayload(T)) {
                    var j: usize = 0;
                    while (j < initialized) : (j += 1) {
                        discardPayload(&copy[j]);
                    }
                }
                self.allocator.free(copy);
            }
            for (self.items, 0..) |item, i| {
                copy[i] = try clonePayload(item);
                initialized = i + 1;
            }
            return .{
                .items = copy,
                .allocator = self.allocator,
            };
        }
    };
}

/// Typed success-or-expected-failure result with payload ownership propagation.
pub fn Result(comptime A: type, comptime E: type) type {
    return union(enum) {
        const Self = @This();

        pub const Success = A;
        pub const Error = E;
        pub const effect_owned_payload = ownsPayload(A) or ownsPayload(E);

        ok: A,
        err: E,

        pub fn deinit(self: *Self) void {
            switch (self.*) {
                .ok => |*v| discardPayload(v),
                .err => |*e| discardPayload(e),
            }
        }

        pub fn clone(self: Self) CloneError!Self {
            return switch (self) {
                .ok => |v| .{ .ok = try clonePayload(v) },
                .err => |e| .{ .err = try clonePayload(e) },
            };
        }
    };
}

/// Summary of the primary computation outcome prior to finalization failures.
pub fn PrimaryOutcome(comptime E: type) type {
    return union(enum) {
        const Self = @This();

        pub const effect_owned_payload = ownsPayload(E);

        succeeded,
        failed: E,
        defected: Defect,
        was_interrupted,

        pub fn deinit(self: *Self) void {
            switch (self.*) {
                .failed => |*e| discardPayload(e),
                .succeeded, .defected, .was_interrupted => {},
            }
        }

        pub fn clone(self: Self) CloneError!Self {
            return switch (self) {
                .succeeded => .succeeded,
                .failed => |e| .{ .failed = try clonePayload(e) },
                .defected => |d| .{ .defected = d },
                .was_interrupted => .was_interrupted,
            };
        }
    };
}

/// Single failure recorded while running a scope finalizer or release action.
pub fn CleanupFailure(comptime E: type) type {
    return union(enum) {
        const Self = @This();

        pub const effect_owned_payload = ownsPayload(E);

        release_failure: E,
        release_defect: Defect,
        release_interrupted,

        pub fn deinit(self: *Self) void {
            switch (self.*) {
                .release_failure => |*e| discardPayload(e),
                .release_defect, .release_interrupted => {},
            }
        }

        pub fn clone(self: Self) CloneError!Self {
            return switch (self) {
                .release_failure => |e| .{ .release_failure = try clonePayload(e) },
                .release_defect => |d| .{ .release_defect = d },
                .release_interrupted => .release_interrupted,
            };
        }
    };
}

/// Singly-linked node storing overflow cleanup failures beyond `Finalization.first`.
pub fn CleanupNode(comptime E: type) type {
    return struct {
        failure: CleanupFailure(E),
        next: ?*CleanupNode(E) = null,
    };
}

/// Accumulator for cleanup failures produced during scope finalization.
pub fn CleanupStorage(comptime E: type) type {
    return struct {
        const Self = @This();
        const Node = CleanupNode(E);

        allocator: ?std.mem.Allocator = null,
        first: ?CleanupFailure(E) = null,
        rest: ?*Node = null,
        tail: ?*Node = null,
        count: usize = 0,
        omitted: usize = 0,
        overflow_recorded: bool = false,

        pub fn init(allocator: ?std.mem.Allocator) Self {
            return .{ .allocator = allocator };
        }

        pub fn retained(self: Self) usize {
            return self.count;
        }

        pub fn isEmpty(self: Self) bool {
            return self.first == null;
        }

        pub fn append(self: *Self, failure: CleanupFailure(E)) void {
            if (self.first == null) {
                self.first = failure;
                self.count = 1;
                return;
            }
            if (self.allocator) |alloc| {
                const node = alloc.create(Node) catch {
                    var dropped = failure;
                    dropped.deinit();
                    self.omitted += 1;
                    self.overflow_recorded = true;
                    return;
                };
                node.* = .{ .failure = failure, .next = null };
                if (self.tail) |t| {
                    t.next = node;
                } else {
                    self.rest = node;
                }
                self.tail = node;
                self.count += 1;
            } else {
                var dropped = failure;
                dropped.deinit();
                self.omitted += 1;
                self.overflow_recorded = true;
            }
        }

        pub fn appendExit(self: *Self, comptime A: type, exit_val: *Exit(A, E)) void {
            switch (exit_val.*) {
                .success => |*v| discardPayload(v),
                .fail => |e| self.append(.{ .release_failure = e }),
                .die => |d| self.append(.{ .release_defect = d }),
                .interrupted => self.append(.release_interrupted),
                .finalization_failed => |*fin| {
                    switch (fin.primary) {
                        .succeeded => {},
                        .failed => |e| self.append(.{ .release_failure = e }),
                        .defected => |d| self.append(.{ .release_defect = d }),
                        .was_interrupted => self.append(.release_interrupted),
                    }
                    self.append(fin.first);
                    var node = fin.rest;
                    while (node) |n| {
                        const next = n.next;
                        self.append(n.failure);
                        if (fin.allocator) |alloc| {
                            alloc.destroy(n);
                        }
                        node = next;
                    }
                    self.omitted += fin.omitted;
                    fin.rest = null;
                    fin.tail = null;
                },
            }
        }

        pub fn appendFailures(self: *Self, failures: []const CleanupFailure(E)) void {
            for (failures) |failure| {
                const copy = failure.clone() catch {
                    self.omitted += 1;
                    self.overflow_recorded = true;
                    continue;
                };
                self.append(copy);
            }
        }

        /// Moves accumulated failures into a `Finalization(E)` value.
        /// Requires `!self.isEmpty()`.
        pub fn intoFinalization(self: *Self, primary: PrimaryOutcome(E)) Finalization(E) {
            const first = self.first orelse @panic("CleanupStorage.intoFinalization called when empty");
            const fin: Finalization(E) = .{
                .primary = primary,
                .first = first,
                .rest = self.rest,
                .tail = self.tail,
                .allocator = self.allocator,
                .omitted = self.omitted,
            };
            self.first = null;
            self.rest = null;
            self.tail = null;
            self.count = 0;
            self.omitted = 0;
            self.overflow_recorded = false;
            return fin;
        }

        pub fn deinit(self: *Self) void {
            if (self.first) |*f| {
                f.deinit();
                self.first = null;
            }
            var node = self.rest;
            while (node) |n| {
                const next = n.next;
                n.failure.deinit();
                if (self.allocator) |alloc| {
                    alloc.destroy(n);
                }
                node = next;
            }
            self.rest = null;
            self.tail = null;
            self.count = 0;
            self.omitted = 0;
            self.overflow_recorded = false;
        }
    };
}

/// Complete finalization failure record carrying the primary outcome plus one or
/// more ordered cleanup failures.
pub fn Finalization(comptime E: type) type {
    return struct {
        const Self = @This();
        const Node = CleanupNode(E);

        pub const effect_owned_payload = true;

        primary: PrimaryOutcome(E),
        first: CleanupFailure(E),
        rest: ?*Node = null,
        tail: ?*Node = null,
        allocator: ?std.mem.Allocator = null,
        omitted: usize = 0,

        pub const Iterator = struct {
            first: CleanupFailure(E),
            yielded_first: bool = false,
            current: ?*const Node,

            pub fn next(self: *Iterator) ?CleanupFailure(E) {
                if (!self.yielded_first) {
                    self.yielded_first = true;
                    return self.first;
                }
                const node = self.current orelse return null;
                self.current = node.next;
                return node.failure;
            }
        };

        pub fn iterator(self: *const Self) Iterator {
            return .{
                .first = self.first,
                .yielded_first = false,
                .current = self.rest,
            };
        }

        pub fn deinit(self: *Self) void {
            self.primary.deinit();
            self.first.deinit();
            var node = self.rest;
            while (node) |n| {
                const next = n.next;
                n.failure.deinit();
                if (self.allocator) |alloc| {
                    alloc.destroy(n);
                }
                node = next;
            }
            self.rest = null;
            self.tail = null;
        }

        pub fn clone(self: Self) CloneError!Self {
            var cloned_primary = try self.primary.clone();
            errdefer cloned_primary.deinit();

            var cloned_first = try self.first.clone();
            errdefer cloned_first.deinit();

            var head: ?*Node = null;
            var tail: ?*Node = null;
            errdefer {
                var cur = head;
                while (cur) |n| {
                    const next = n.next;
                    n.failure.deinit();
                    if (self.allocator) |alloc| {
                        alloc.destroy(n);
                    }
                    cur = next;
                }
            }

            if (self.rest != null) {
                const alloc = self.allocator orelse return error.MissingRuntimeStorage;
                var cur = self.rest;
                while (cur) |n| : (cur = n.next) {
                    const new_node = try alloc.create(Node);
                    errdefer alloc.destroy(new_node);
                    new_node.* = .{
                        .failure = try n.failure.clone(),
                        .next = null,
                    };
                    if (tail) |t| {
                        t.next = new_node;
                    } else {
                        head = new_node;
                    }
                    tail = new_node;
                }
            }

            return .{
                .primary = cloned_primary,
                .first = cloned_first,
                .rest = head,
                .tail = tail,
                .allocator = self.allocator,
                .omitted = self.omitted,
            };
        }
    };
}

/// Non-owning read-only observation view of an `Exit(A, E)`.
pub fn ObservedExit(comptime A: type, comptime E: type) type {
    return union(enum) {
        success: *const A,
        fail: *const E,
        die: Defect,
        interrupted,
        finalization_failed: *const Finalization(E),
    };
}

/// Full terminal outcome of an `Effect(A, E, R)` execution.
pub fn Exit(comptime A: type, comptime E: type) type {
    return union(enum) {
        const Self = @This();

        pub const Success = A;
        pub const Error = E;
        pub const effect_owned_payload = true;

        success: A,
        fail: E,
        die: Defect,
        interrupted,
        finalization_failed: Finalization(E),

        pub fn deinit(self: *Self) void {
            switch (self.*) {
                .success => |*v| discardPayload(v),
                .fail => |*e| discardPayload(e),
                .finalization_failed => |*f| f.deinit(),
                .die, .interrupted => {},
            }
        }

        pub fn clone(self: Self) CloneError!Self {
            return switch (self) {
                .success => |v| .{ .success = try clonePayload(v) },
                .fail => |e| .{ .fail = try clonePayload(e) },
                .die => |d| .{ .die = d },
                .interrupted => .interrupted,
                .finalization_failed => |f| .{ .finalization_failed = try f.clone() },
            };
        }

        pub fn observe(self: *const Self) ObservedExit(A, E) {
            return switch (self.*) {
                .success => |*v| .{ .success = v },
                .fail => |*e| .{ .fail = e },
                .die => |d| .{ .die = d },
                .interrupted => .interrupted,
                .finalization_failed => |*f| .{ .finalization_failed = f },
            };
        }

        pub fn primaryOutcome(self: *const Self) PrimaryOutcome(E) {
            return switch (self.*) {
                .success => .succeeded,
                .fail => |e| .{ .failed = e },
                .die => |d| .{ .defected = d },
                .interrupted => .was_interrupted,
                .finalization_failed => |f| f.primary,
            };
        }
    };
}

/// Simple two-element product value used by transactional combinators.
pub fn Pair(comptime A: type, comptime B: type) type {
    return struct {
        const Self = @This();
        pub const effect_owned_payload = ownsPayload(A) or ownsPayload(B);

        left: A,
        right: B,

        pub fn deinit(self: *Self) void {
            discardPayload(&self.left);
            discardPayload(&self.right);
        }

        pub fn clone(self: Self) CloneError!Self {
            var left = try clonePayload(self.left);
            errdefer discardPayload(&left);
            const right = try clonePayload(self.right);
            return .{ .left = left, .right = right };
        }
    };
}

/// Converts a failure value into `Target` error type (or recasts a non-success
/// `Exit(OldA, E)` into `Exit(Target, E)`) when statically compatible.
pub fn castFailure(comptime Target: type, value: anytype) if (@typeInfo(@TypeOf(value)) == .@"union" and @hasDecl(@TypeOf(value), "Success") and @hasDecl(@TypeOf(value), "Error") and @TypeOf(value) == Exit(@TypeOf(value).Success, @TypeOf(value).Error)) Exit(Target, @TypeOf(value).Error) else Target {
    const Source = @TypeOf(value);
    if (@typeInfo(Source) == .@"union" and @hasDecl(Source, "Success") and @hasDecl(Source, "Error") and Source == Exit(Source.Success, Source.Error)) {
        return switch (value) {
            .success => unreachable,
            .fail => |e| .{ .fail = e },
            .die => |d| .{ .die = d },
            .interrupted => .interrupted,
            .finalization_failed => |f| .{ .finalization_failed = f },
        };
    }
    if (Source == Target) return value;

    const src_info = @typeInfo(Source);
    const dst_info = @typeInfo(Target);

    if (src_info == .error_set and dst_info == .error_set) {
        return @errorCast(value);
    }
    if (dst_info == .@"union" and dst_info.@"union".tag_type != null) {
        inline for (dst_info.@"union".field_names, dst_info.@"union".field_types) |name, F| {
            if (F == Source) {
                return @unionInit(Target, name, value);
            }
        }
    }
    if ((dst_info == .@"struct" or dst_info == .@"union" or dst_info == .@"enum") and @hasDecl(Target, "from")) {
        return Target.from(value);
    }

    @compileError("cannot castFailure from " ++ @typeName(Source) ++ " to " ++ @typeName(Target));
}

fn mapCleanupFailureCaptured(
    comptime E1: type,
    comptime E2: type,
    failure: CleanupFailure(E1),
    ctx: anytype,
    comptime mapper: fn (@TypeOf(ctx), E1) E2,
) CleanupFailure(E2) {
    return switch (failure) {
        .release_failure => |e| .{ .release_failure = mapper(ctx, e) },
        .release_defect => |d| .{ .release_defect = d },
        .release_interrupted => .release_interrupted,
    };
}

/// Maps the error channel of an `Exit(A, E1)` into `Exit(A, E2)` using a stateless `mapper`.
pub fn mapError(
    comptime A: type,
    comptime E1: type,
    comptime E2: type,
    exit_val: Exit(A, E1),
    comptime mapper: fn (E1) E2,
) Exit(A, E2) {
    const Wrapper = struct {
        fn call(_: void, err: E1) E2 {
            return mapper(err);
        }
    };
    return mapErrorCaptured(A, E1, E2, exit_val, {}, Wrapper.call);
}

/// Maps the error channel of an `Exit(A, E1)` into `Exit(A, E2)` using a context-capturing `mapper`.
pub fn mapErrorCaptured(
    comptime A: type,
    comptime E1: type,
    comptime E2: type,
    exit_val: Exit(A, E1),
    ctx: anytype,
    comptime mapper: fn (@TypeOf(ctx), E1) E2,
) Exit(A, E2) {
    return switch (exit_val) {
        .success => |v| .{ .success = v },
        .fail => |e| .{ .fail = mapper(ctx, e) },
        .die => |d| .{ .die = d },
        .interrupted => .interrupted,
        .finalization_failed => |fin| blk: {
            const mapped_primary: PrimaryOutcome(E2) = switch (fin.primary) {
                .succeeded => .succeeded,
                .failed => |e| .{ .failed = mapper(ctx, e) },
                .defected => |d| .{ .defected = d },
                .was_interrupted => .was_interrupted,
            };
            const mapped_first = mapCleanupFailureCaptured(E1, E2, fin.first, ctx, mapper);

            var head: ?*CleanupNode(E2) = null;
            var tail: ?*CleanupNode(E2) = null;
            var omitted = fin.omitted;

            var cur = fin.rest;
            while (cur) |n| {
                const next = n.next;
                const mapped_failure = mapCleanupFailureCaptured(E1, E2, n.failure, ctx, mapper);
                if (fin.allocator) |alloc| {
                    alloc.destroy(n);
                    if (alloc.create(CleanupNode(E2))) |new_node| {
                        new_node.* = .{ .failure = mapped_failure, .next = null };
                        if (tail) |t| {
                            t.next = new_node;
                        } else {
                            head = new_node;
                        }
                        tail = new_node;
                    } else |_| {
                        var dropped = mapped_failure;
                        dropped.deinit();
                        omitted += 1;
                    }
                } else {
                    var dropped = mapped_failure;
                    dropped.deinit();
                    omitted += 1;
                }
                cur = next;
            }

            break :blk .{
                .finalization_failed = .{
                    .primary = mapped_primary,
                    .first = mapped_first,
                    .rest = head,
                    .tail = tail,
                    .allocator = fin.allocator,
                    .omitted = omitted,
                },
            };
        },
    };
}

test "requireEscapable admits pointer-free values and owner witnesses" {
    const Plain = struct { x: u64, flag: bool, nested: ?[4]u8 };
    const Witness = struct {
        pub const effect_output_owner_witness = true;
        raw_ptr: *anyopaque,
    };

    comptime {
        requireEscapable(void, "success");
        requireEscapable(u64, "success");
        requireEscapable(Plain, "success");
        requireEscapable(Witness, "success");
        requireEscapable(OwnedSlice(u8), "success");
    }
}

test "OwnedSlice, Result, CleanupStorage, Finalization, Exit, and mapError" {
    var backing: [2048]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&backing);
    const alloc = fba.allocator();

    const buf = try alloc.alloc(u8, 3);
    @memcpy(buf, "abc");
    var slice = OwnedSlice(u8).init(alloc, buf);
    var cloned_slice = try slice.clone();
    try std.testing.expectEqualStrings("abc", cloned_slice.asSlice());
    slice.deinit();
    cloned_slice.deinit();

    var storage = CleanupStorage(u32).init(alloc);
    storage.append(.{ .release_failure = 10 });
    storage.append(.{ .release_defect = Defect.out_of_memory("oom") });
    try std.testing.expectEqual(@as(usize, 2), storage.retained());

    var exit_val: Exit(u64, u32) = .{
        .finalization_failed = storage.intoFinalization(.{ .failed = 7 }),
    };
    const primary = exit_val.primaryOutcome();
    try std.testing.expectEqual(@as(u32, 7), primary.failed);

    var mapped = mapError(u64, u32, u64, exit_val, struct {
        fn widen(e: u32) u64 {
            return @as(u64, e) * 2;
        }
    }.widen);
    defer mapped.deinit();

    var it = mapped.finalization_failed.iterator();
    try std.testing.expectEqual(@as(u64, 20), it.next().?.release_failure);
    try std.testing.expectEqual(Defect.Kind.out_of_memory, it.next().?.release_defect.kind);
    try std.testing.expect(it.next() == null);
}
