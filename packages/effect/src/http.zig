//! Managed HTTP requests over a caller-provided transport and I/O environment.
const diagnostics = @import("runtime/diagnostics.zig");
const std = @import("std");
const outcomes = @import("core/outcome.zig");
const effects = @import("core/effect.zig");
const rt = @import("runtime/state.zig");
const Cancellation = @import("core/cancellation.zig").Cancellation;
const native_operation = @import("runtime/native_operation.zig");

const err_http_buffers_empty: []const u8 = "HTTP transfer and redirect buffers must be non-empty";
const err_invalid_http_header: []const u8 = "invalid HTTP header";

/// Typed failure channel combining domain and provider errors.
pub const Failure = union(enum) { transport: outcomes.Defect, http: std.http.Status, decode: outcomes.Defect };
/// Typed request payload or request record for this operation.
pub const Request = struct {
    uri: []const u8,
    method: std.http.Method,
    headers: []const std.http.Header,
    body: ?[]const u8,
};
/// HTTP transport interface selected by the caller. The callback receives
/// borrowed provider state, a request, and an optional cancellation token;
/// it returns a typed `Exit(NativeResponse, Failure)`.
pub const Transport = struct {
    userdata: *anyopaque,
    /// Parameters: borrowed provider context, request, and cancellation token.
    /// Returns a native response on success or a typed transport/HTTP failure.
    send: *const fn (*anyopaque, Request, ?*const Cancellation) outcomes.Exit(NativeResponse, Failure),
};
/// Provider-owned response handle. The vtable determines how response bytes
/// are read, cancellation is forwarded, and the handle is disposed.
pub const NativeResponse = struct {
    userdata: *anyopaque,
    status: std.http.Status,
    vtable: *const VTable,
    /// Typed function-pointer interface for this capability. Implement every
    /// hook with the exact signature below; keep the table valid while the
    /// capability or pending work can invoke it.
    pub const VTable = struct {
        /// Read the selected value.
        /// Parameters (callback order):
        /// - `1: *anyopaque`: opaque provider or handle context; keep it live until the hook and any retained work complete.
        /// - `2: ?*const Cancellation`: optional borrowed cancellation token.
        /// Returns (`outcomes.Exit(outcomes.OwnedSlice(u8), Failure)`): typed terminal Exit, including defect and interruption outcomes.
        read: *const fn (*anyopaque, ?*const Cancellation) outcomes.Exit(outcomes.OwnedSlice(u8), Failure),
        // Cancellation only forwards a request; it never joins or disposes an
        // operation owned by another caller. Disposal follows all active reads.
        /// Request cancellation.
        /// Parameters (callback order):
        /// - `1: *anyopaque`: opaque provider or handle context; keep it live until the hook and any retained work complete.
        /// Returns (`?outcomes.Defect`): `null` when cancellation was forwarded;
        /// a defect explains why the provider could not forward it.
        cancel: *const fn (*anyopaque) ?outcomes.Defect,
        /// Release a native resource.
        /// Parameters (callback order):
        /// - `1: *anyopaque`: opaque provider or handle context; keep it live until the hook and any retained work complete.
        /// Returns (`outcomes.Exit(void, Failure)`): typed terminal Exit, including defect and interruption outcomes.
        dispose: *const fn (*anyopaque) outcomes.Exit(void, Failure),
    };
};

/// Typed response payload or response record for this operation.
pub const Response = struct {
    const Self = @This();
    allocator: std.mem.Allocator,
    io: std.Io,
    native: NativeResponse = undefined,
    mutex: std.Io.Mutex = .init,
    reading: std.Io.Mutex = .init,
    closing: std.Io.Mutex = .init,
    changed: std.Io.Condition = .init,
    lifetime: Cancellation = .{},
    registration: Cancellation.Registration = undefined,
    cancel_failure: ?outcomes.Defect = null,
    active: usize = 0,
    closed: bool = false,
    disposed: bool = false,
    body: ?outcomes.Exit(outcomes.OwnedSlice(u8), Failure) = null,
    result: outcomes.Exit(void, Failure) = .{ .success = {} },

    /// Acquire a resource from the selected capability.
    /// Allocates strictly from sealed `R.memory` and extracts `std.Io` from either
    /// `R.io: std.Io` or an `IoTopology` exposing `controlIo()`.
    /// Parameters:
    /// - `env: anytype`: Borrowed caller environment supplying sealed `memory: Memory`, `io`, and selected capabilities.
    /// - `transport: Transport`: Caller-supplied capability or scoped state; no concrete backend is selected
    ///   here.
    /// - `request: Request`: HTTP request borrowed through response acquisition and cleanup.
    /// - `token: ?*const Cancellation`: Cancellation token observed by this operation; its owner must outlive pending
    ///   work.
    /// Returns (`outcomes.Exit(*Self, Failure)`): Carries `*Self` on `.success` or `Failure` on `.fail`; `.die`, `.interrupt`, and `.cleanup` preserve other terminal causes.
    pub fn acquire(env: anytype, transport: Transport, request: Request, token: ?*const Cancellation) outcomes.Exit(*Self, Failure) {
        const R = @typeInfo(@TypeOf(env)).pointer.child;
        const svcs = rt.services(R, env);
        const alloc = effects.resolveWorkAllocator(R, env, svcs) orelse
            return .{ .die = outcomes.Defect.init(.invalid_configuration, diagnostics.missing_runtime_storage) };
        const io = svcs.io orelse
            return .{ .die = outcomes.Defect.init(.provider_unavailable, diagnostics.provider_unavailable) };
        const response = alloc.create(Self) catch return .{ .die = outcomes.Defect.out_of_memory("HTTP response allocation failed") };
        response.* = .{ .allocator = alloc, .io = io };
        const received = transport.send(transport.userdata, request, token);
        if (received != .success) {
            alloc.destroy(response);
            return effects.recastFailureExit(*Self, Failure, received);
        }
        response.native = received.success;
        response.lifetime.register(&response.registration, @ptrCast(response), cancelNative);
        return .{ .success = response };
    }
    /// Read the HTTP response status.
    /// Parameters:
    /// - `self: *const Self`: Borrowed receiver; the caller keeps the referenced object alive through this call, and this pointer cannot mutate it.
    /// Returns (`std.http.Status`): The HTTP status parsed from the response.
    pub fn status(self: *const Self) std.http.Status {
        return self.native.status;
    }
    fn cancelNative(data: *anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(data));
        self.cancel_failure = self.native.vtable.cancel(self.native.userdata);
    }
    /// Read response bytes while observing cancellation.
    /// Parameters:
    /// - `self: *Self`: Mutable borrowed receiver; this method may change or invalidate its state, as specified in the operation contract.
    /// - `token: ?*const Cancellation`: Cancellation token observed by this operation; its owner must outlive pending
    ///   work.
    /// Returns (`outcomes.Exit(outcomes.OwnedSlice(u8), Failure)`): Carries `outcomes.OwnedSlice(u8)` on `.success` or `Failure` on `.fail`; `.die`, `.interrupt`, and `.cleanup` preserve other terminal causes.
    pub fn readToken(self: *Self, token: ?*const Cancellation) outcomes.Exit(outcomes.OwnedSlice(u8), Failure) {
        self.mutex.lockUncancelable(self.io);
        if (self.closed) {
            self.mutex.unlock(self.io);
            return .interrupted;
        }
        self.active += 1;
        self.mutex.unlock(self.io);
        defer {
            self.mutex.lockUncancelable(self.io);
            self.active -= 1;
            self.changed.broadcast(self.io);
            self.mutex.unlock(self.io);
        }
        self.reading.lock(self.io) catch return .interrupted;
        defer self.reading.unlock(self.io);
        var local: Cancellation = .{};
        const Link = struct {
            fn cancel(data: *anyopaque) void {
                const cancellation: *Cancellation = @ptrCast(@alignCast(data));
                cancellation.request();
            }
        };
        var lifetime: Cancellation.Registration = undefined;
        var caller: Cancellation.Registration = undefined;
        self.lifetime.register(&lifetime, @ptrCast(&local), Link.cancel);
        if (token) |origin| {
            @constCast(origin).register(&caller, @ptrCast(self), struct {
                fn abort(data: *anyopaque) void {
                    const response: *Self = @ptrCast(@alignCast(data));
                    response.lifetime.request();
                }
            }.abort);
        }
        defer {
            if (token != null) caller.unregister();
            lifetime.unregister();
        }
        if (local.isRequested()) return .interrupted;
        if (self.body == null) self.body = self.native.vtable.read(self.native.userdata, &local);
        if (local.isRequested()) return .interrupted;
        return self.body.?.clone() catch .{ .die = outcomes.Defect.out_of_memory("failed to clone HTTP response body") };
    }
    /// Close this scoped resource.
    /// Parameters:
    /// - `self: *Self`: Mutable borrowed receiver; this method may change or invalidate its state, as specified in the operation contract.
    /// Returns (`outcomes.Exit(void, Failure)`): Carries no value on `.success` or `Failure` on `.fail`; `.die`, `.interrupt`, and `.cleanup` preserve other terminal causes.
    pub fn close(self: *Self) outcomes.Exit(void, Failure) {
        const protection = self.io.swapCancelProtection(.blocked);
        defer _ = self.io.swapCancelProtection(protection);
        self.closing.lockUncancelable(self.io);
        defer self.closing.unlock(self.io);
        if (self.disposed) return self.result.clone() catch .{ .die = outcomes.Defect.out_of_memory("failed to clone HTTP close result") };
        self.mutex.lockUncancelable(self.io);
        self.closed = true;
        self.mutex.unlock(self.io);
        self.lifetime.request();
        self.mutex.lockUncancelable(self.io);
        while (self.active != 0) self.changed.waitUncancelable(self.io, &self.mutex);
        self.mutex.unlock(self.io);
        self.registration.unregister();
        var storage = outcomes.CleanupStorage(Failure).init(self.allocator);
        if (self.cancel_failure) |defect| {
            storage.append(.{ .release_defect = defect });
        }
        var dispose_exit = self.native.vtable.dispose(self.native.userdata);
        storage.appendExit(void, &dispose_exit);
        if (!storage.isEmpty()) {
            self.result = .{ .finalization_failed = storage.intoFinalization(.succeeded) };
        } else {
            self.result = .{ .success = {} };
        }
        self.disposed = true;
        return self.result.clone() catch .{ .die = outcomes.Defect.out_of_memory("failed to clone HTTP close result") };
    }
    /// Release resources owned by this value.
    /// Parameters:
    /// - `self: *Self`: Mutable borrowed receiver; this method may change or invalidate its state, as specified in the operation contract.
    /// Returns (`void`): no value.
    pub fn deinit(self: *Self) void {
        std.debug.assert(self.disposed and self.active == 0);
        if (self.body) |*body| body.deinit();
        self.result.deinit();
        self.allocator.destroy(self);
    }
};

fn freeHeaders(allocator: std.mem.Allocator, headers: []std.http.Header) void {
    for (headers) |header| {
        allocator.free(header.name);
        allocator.free(header.value);
    }
    allocator.free(headers);
}

fn cloneHeaders(allocator: std.mem.Allocator, headers: []const std.http.Header) error{OutOfMemory}![]std.http.Header {
    const owned = try allocator.alloc(std.http.Header, headers.len);
    var copied: usize = 0;
    errdefer {
        for (owned[0..copied]) |header| {
            allocator.free(header.name);
            allocator.free(header.value);
        }
        allocator.free(owned);
    }
    for (headers, owned) |header, *dst| {
        const name = try allocator.dupe(u8, header.name);
        errdefer allocator.free(name);
        const value = try allocator.dupe(u8, header.value);
        dst.* = .{ .name = name, .value = value };
        copied += 1;
    }
    return owned;
}

/// Native HTTP policy is entirely consumer supplied. Its Client carries the
/// consumer allocator (drawn from sealed `R.memory` or bounded scratch) and
/// I/O provider; no hidden client, arena, or redirect policy.
pub const Native = struct {
    client: *std.http.Client,
    options: std.http.Client.RequestOptions,
    redirect_buffer_bytes: usize,
    transfer_buffer_bytes: usize,
    maximum_body_bytes: usize,

    /// Expose this implementation as an HTTP transport capability.
    /// Parameters:
    /// - `self: *Native`: Mutable borrowed receiver; this method may change or invalidate its state, as specified in the operation contract.
    /// Returns (`Transport`): A capability adapter referencing the selected implementation; keep its backing state alive while in use.
    pub fn transport(self: *Native) Transport {
        return .{ .userdata = self, .send = send };
    }
    const Owner = struct {
        adapter: *Native,
        allocator: std.mem.Allocator,
        request: std.http.Client.Request = undefined,
        response: std.http.Client.Response = undefined,
        redirects: []u8,
        transfers: []u8,
        payload: ?[]u8,
        io: std.Io,
        cancelled: std.atomic.Value(bool) = .init(false),
        uri: []u8,
        method: std.http.Method,
        headers: []std.http.Header,

        fn sendBody(self: *@This()) outcomes.Exit(NativeResponse, Failure) {
            const uri = std.Uri.parse(self.uri) catch |err| return transportFailure(NativeResponse, err);
            var options = self.adapter.options;
            options.extra_headers = self.headers;
            self.request = self.adapter.client.request(self.method, uri, options) catch |err| return transportFailure(NativeResponse, err);
            var owned = true;
            defer if (owned) self.request.deinit();
            if (self.payload) |body| {
                self.request.transfer_encoding = .{ .content_length = body.len };
                self.request.sendBodyComplete(body) catch |err| return transportFailure(NativeResponse, err);
            } else self.request.sendBodiless() catch |err| return transportFailure(NativeResponse, err);
            self.response = self.request.receiveHead(self.redirects) catch |err| return transportFailure(NativeResponse, err);
            owned = false;
            return .{ .success = .{ .userdata = self, .status = self.response.head.status, .vtable = &.{ .read = read, .cancel = cancel, .dispose = dispose } } };
        }
        fn read(data: *anyopaque, token: ?*const Cancellation) outcomes.Exit(outcomes.OwnedSlice(u8), Failure) {
            const self: *@This() = @ptrCast(@alignCast(data));
            if (self.cancelled.load(.acquire)) return .interrupted;
            var op = native_operation.NativeOperation(outcomes.OwnedSlice(u8), Failure).start(self.io, readBody, .{self});
            defer op.deinit();
            if (token) |tok| op.attachCancellation(tok);
            return op.await();
        }
        fn readBody(self: *@This()) outcomes.Exit(outcomes.OwnedSlice(u8), Failure) {
            const bytes = self.response.reader(self.transfers).allocRemaining(self.allocator, .limited(self.adapter.maximum_body_bytes)) catch |err| return decodeFailure(err);
            return .{ .success = .{ .items = bytes, .allocator = self.allocator } };
        }
        fn cancel(data: *anyopaque) ?outcomes.Defect {
            const self: *@This() = @ptrCast(@alignCast(data));
            self.cancelled.store(true, .release);
            return null;
        }
        fn dispose(data: *anyopaque) outcomes.Exit(void, Failure) {
            const self: *@This() = @ptrCast(@alignCast(data));
            self.request.deinit();
            destroy(self);
            return .{ .success = {} };
        }
        fn destroy(self: *@This()) void {
            const allocator = self.allocator;
            freeHeaders(allocator, self.headers);
            allocator.free(self.uri);
            allocator.free(self.redirects);
            allocator.free(self.transfers);
            if (self.payload) |body| allocator.free(body);
            allocator.destroy(self);
        }
    };
    fn createOwner(
        self: *Native,
        allocator: std.mem.Allocator,
        request: Request,
    ) error{OutOfMemory}!*Owner {
        const owner = try allocator.create(Owner);
        errdefer allocator.destroy(owner);
        const redirects = try allocator.alloc(u8, self.redirect_buffer_bytes);
        errdefer allocator.free(redirects);
        const transfers = try allocator.alloc(u8, self.transfer_buffer_bytes);
        errdefer allocator.free(transfers);
        const payload: ?[]u8 = if (request.body) |body|
            try allocator.dupe(u8, body)
        else
            null;
        errdefer if (payload) |body| allocator.free(body);
        const uri = try allocator.dupe(u8, request.uri);
        errdefer allocator.free(uri);
        const headers = try cloneHeaders(allocator, request.headers);
        errdefer freeHeaders(allocator, headers);

        owner.* = .{
            .adapter = self,
            .allocator = allocator,
            .redirects = redirects,
            .transfers = transfers,
            .payload = payload,
            .io = self.client.io,
            .uri = uri,
            .method = request.method,
            .headers = headers,
        };
        return owner;
    }
    fn send(data: *anyopaque, request: Request, token: ?*const Cancellation) outcomes.Exit(NativeResponse, Failure) {
        const self: *Native = @ptrCast(@alignCast(data));
        if (self.transfer_buffer_bytes == 0 or self.redirect_buffer_bytes == 0) return .{ .fail = .{ .transport = .{ .kind = .invalid_configuration, .message = err_http_buffers_empty } } };
        for (request.headers) |header| {
            if (header.name.len == 0 or std.mem.indexOfAny(u8, header.name, ":\r\n") != null or std.mem.indexOfAny(u8, header.value, "\r\n") != null) return .{ .fail = .{ .transport = .{ .kind = .invalid_configuration, .message = err_invalid_http_header } } };
        }
        const owner = self.createOwner(self.client.allocator, request) catch
            return .{ .die = outcomes.Defect.out_of_memory("HTTP request state allocation failed") };
        var op = native_operation.NativeOperation(NativeResponse, Failure).start(owner.io, Owner.sendBody, .{owner});
        defer op.deinit();
        if (token) |tok| op.attachCancellation(tok);
        const received = op.await();
        if (received != .success) Owner.destroy(owner);
        return received;
    }
};
fn transportFailure(comptime A: type, err: anyerror) outcomes.Exit(A, Failure) {
    if (err == error.Canceled) return .interrupted;
    if (err == error.OutOfMemory) return .{ .die = outcomes.Defect.out_of_memory("HTTP transport out of memory") };
    return .{ .fail = .{ .transport = .{ .kind = .native_failure, .message = @errorName(err) } } };
}
fn decodeFailure(err: anyerror) outcomes.Exit(outcomes.OwnedSlice(u8), Failure) {
    if (err == error.Canceled) return .interrupted;
    if (err == error.OutOfMemory) return .{ .die = outcomes.Defect.out_of_memory("HTTP decode out of memory") };
    return .{ .fail = .{ .decode = .{ .kind = .native_failure, .message = @errorName(err) } } };
}
