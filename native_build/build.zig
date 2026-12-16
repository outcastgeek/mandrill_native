const std = @import("std");
pub const mojo = @import("mojo.zig");
pub const rust = @import("rust.zig");
pub const cmake = @import("cmake.zig");
pub const vite_assets = @import("vite_assets.zig");
pub const i18n_locales = @import("i18n_locales.zig");
pub const rust_floors = @import("rust_floors.zig");
pub const examples = @import("examples.zig");
pub fn build(b: *std.Build) void {
    _ = b.addModule("c_abi", .{ .root_source_file = b.path("interop/c_abi.zig") });
}
