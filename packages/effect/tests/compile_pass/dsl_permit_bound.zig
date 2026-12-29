const std = @import("std");
const fx = @import("effect");
const CTRL = fx.io.IoDomainId.named("control");
pub fn main() void {
    _ = fx.dsl.permits.semaphoreStatic(CTRL, std.heap.page_allocator, @as(std.Io, undefined), 1, 1) catch return;
}
