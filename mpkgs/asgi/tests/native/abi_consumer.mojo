"""Direct C-ABI consumer verifying both static and shared libasgi artifacts."""

from std.ffi import external_call
from std.testing import assert_equal


def main() raises:
    assert_equal(
        external_call["asgi_native_demand_smoke", Int32](UInt32(8)), Int32(1)
    )
    assert_equal(
        external_call["asgi_native_demand_smoke", Int32](UInt32(0)), Int32(0)
    )
