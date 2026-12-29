//! Console output capability with zero-allocation buffer and `std.Io.Writer` backends.
//!
//! `TextConsole` writes directly into caller-supplied `memory/buffer.zig` `TextLease`
//! handles without any intermediate string or heap allocation. `NativeConsole` writes
//! directly through injected `std.Io.Writer` instances.

const std = @import("std");
const buffer = @import("../memory/buffer.zig");
const outcomes = @import("../core/outcome.zig");

/// Typed failures returned by console write operations.
pub const ConsoleError = error{
    CapacityExceeded,
    InvalidUtf8,
    WriteFailed,
};

/// Capability vtable for writing UTF-8 text to standard output and standard error.
pub const Console = struct {
    userdata: ?*anyopaque,
    vtable: *const VTable,

    /// Function-pointer table implemented by concrete console providers.
    /// The caller keeps both `userdata` and `vtable` alive for every invocation.
    pub const VTable = struct {
        write_out: *const fn (?*anyopaque, []const u8) outcomes.Result(void, ConsoleError),
        write_err: *const fn (?*anyopaque, []const u8) outcomes.Result(void, ConsoleError),
    };

    /// Construct a non-owning `Console` capability borrowing `data` and `vtable`.
    pub fn fromProvider(data: ?*anyopaque, vtable: *const VTable) Console {
        return .{
            .userdata = data,
            .vtable = vtable,
        };
    }

    /// Write `text` directly to standard output.
    pub fn writeOut(self: Console, text: []const u8) outcomes.Result(void, ConsoleError) {
        return self.vtable.write_out(self.userdata, text);
    }

    /// Write `text` directly to standard error.
    pub fn writeErr(self: Console, text: []const u8) outcomes.Result(void, ConsoleError) {
        return self.vtable.write_err(self.userdata, text);
    }

    /// Write `text` followed by a newline (`\n`) to standard output without buffering.
    pub fn writeLineOut(self: Console, text: []const u8) outcomes.Result(void, ConsoleError) {
        switch (self.writeOut(text)) {
            .ok => {},
            .err => |e| return .{ .err = e },
        }
        return self.writeOut("\n");
    }

    /// Write `text` followed by a newline (`\n`) to standard error without buffering.
    pub fn writeLineErr(self: Console, text: []const u8) outcomes.Result(void, ConsoleError) {
        switch (self.writeErr(text)) {
            .ok => {},
            .err => |e| return .{ .err = e },
        }
        return self.writeErr("\n");
    }
};

/// Console backend appending UTF-8 text directly into caller-supplied `TextLease`
/// slots from `memory/buffer.zig` with zero intermediate heap allocations.
pub const TextConsole = struct {
    stdout: *buffer.TextLease,
    stderr: *buffer.TextLease,

    const vtable: Console.VTable = .{
        .write_out = writeOutImpl,
        .write_err = writeErrImpl,
    };

    /// Bind `stdout` and `stderr` leases borrowed from the caller.
    pub fn init(stdout: *buffer.TextLease, stderr: *buffer.TextLease) TextConsole {
        return .{
            .stdout = stdout,
            .stderr = stderr,
        };
    }

    /// Expose this `TextConsole` as a `Console` capability.
    /// The caller must keep `self` and both referenced `TextLease`s alive while in use.
    pub fn console(self: *TextConsole) Console {
        return Console.fromProvider(@ptrCast(self), &vtable);
    }

    fn mapBufferError(err: @import("../memory/types.zig").MemoryError) ConsoleError {
        return switch (err) {
            error.InvalidUtf8Boundary => error.InvalidUtf8,
            error.ValueTooLarge, error.CapacityExceeded, error.ArithmeticOverflow => error.CapacityExceeded,
            else => error.WriteFailed,
        };
    }

    fn writeOutImpl(raw: ?*anyopaque, text: []const u8) outcomes.Result(void, ConsoleError) {
        const self: *TextConsole = @ptrCast(@alignCast(raw.?));
        self.stdout.appendStr(text) catch |err| return .{ .err = mapBufferError(err) };
        return .{ .ok = {} };
    }

    fn writeErrImpl(raw: ?*anyopaque, text: []const u8) outcomes.Result(void, ConsoleError) {
        const self: *TextConsole = @ptrCast(@alignCast(raw.?));
        self.stderr.appendStr(text) catch |err| return .{ .err = mapBufferError(err) };
        return .{ .ok = {} };
    }
};

/// Console backend writing directly through injected `std.Io.Writer` streams.
pub const NativeConsole = struct {
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,

    const vtable: Console.VTable = .{
        .write_out = writeOutImpl,
        .write_err = writeErrImpl,
    };

    /// Bind caller-owned `std.Io.Writer` handles for stdout and stderr.
    pub fn init(stdout: *std.Io.Writer, stderr: *std.Io.Writer) NativeConsole {
        return .{
            .stdout = stdout,
            .stderr = stderr,
        };
    }

    /// Expose this `NativeConsole` as a `Console` capability.
    /// The caller must keep `self` and both referenced writers alive while in use.
    pub fn console(self: *NativeConsole) Console {
        return Console.fromProvider(@ptrCast(self), &vtable);
    }

    fn writeOutImpl(raw: ?*anyopaque, text: []const u8) outcomes.Result(void, ConsoleError) {
        const self: *NativeConsole = @ptrCast(@alignCast(raw.?));
        self.stdout.writeAll(text) catch return .{ .err = error.WriteFailed };
        return .{ .ok = {} };
    }

    fn writeErrImpl(raw: ?*anyopaque, text: []const u8) outcomes.Result(void, ConsoleError) {
        const self: *NativeConsole = @ptrCast(@alignCast(raw.?));
        self.stderr.writeAll(text) catch return .{ .err = error.WriteFailed };
        return .{ .ok = {} };
    }
};
