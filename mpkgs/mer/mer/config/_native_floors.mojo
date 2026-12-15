"""Internal native backend memory floors for `@mpkgs/mer`.

Checked-in fallback uses `UnprobedRustFloors` so IDE/LSP analysis inside `mpkgs/mer`
stays self-contained with zero generated files in the source tree. When Zig packages
`mer.mojoc`, this module is replaced inside the staged package with exact `.a`-probed
constants so all consumers get automatic `comptime` floor enforcement without ever
importing or configuring native floors.
"""

from .budget import UnprobedRustFloors

comptime _NativeFloors = UnprobedRustFloors
