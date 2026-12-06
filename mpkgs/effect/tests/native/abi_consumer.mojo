"""Direct C ABI consumer linked against either Effect native artifact."""

from std.ffi import external_call
from std.testing import assert_equal


def main() raises:
    assert_equal(
        external_call["effect_outcome_succeeded", Int32](Int32(0)), Int32(1)
    )
    assert_equal(
        external_call["effect_outcome_succeeded", Int32](Int32(1)), Int32(0)
    )
    assert_equal(
        external_call["effect_outcome_succeeded", Int32](Int32(-1)), Int32(0)
    )
