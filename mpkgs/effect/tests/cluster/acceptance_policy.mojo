"""Checked legacy lowering and statically typed acceptance policy construction."""
from std.testing import assert_equal, assert_true
from effect.cluster.types import (
    AcceptancePolicy,
    PositiveAttempts,
    PayloadConflictPolicy,
    ClusterError,
)
from effect.cluster.dsl import acceptance_policy
from effect.time.schedule import Duration


def main() raises:
    var attempts: PositiveAttempts
    try:
        attempts = PositiveAttempts(UInt32.max)
    except:
        raise Error("positive attempts")
    var policy = AcceptancePolicy.new(
        Duration(10), Duration(20), attempts, PayloadConflictPolicy.reject()
    )
    assert_equal(policy.maximum_attempts.value(), UInt32.max)
    assert_equal(policy.payload_conflict.value(), AcceptancePolicy.Reject)
    var declared = acceptance_policy(
        Duration(10),
        Duration(20),
        attempts,
        PayloadConflictPolicy.report_existing(),
    )
    assert_equal(
        declared.payload_conflict.value(), AcceptancePolicy.ReportExisting
    )
    var legacy: AcceptancePolicy
    try:
        legacy = AcceptancePolicy(
            Duration(10), Duration(20), UInt32(3), AcceptancePolicy.Reject
        )
    except:
        raise Error("checked legacy policy")
    assert_equal(legacy.maximum_attempts.value(), UInt32(3))
    var zero = False
    try:
        _ = AcceptancePolicy(
            Duration(10), Duration(20), UInt32(0), AcceptancePolicy.Reject
        )
    except error:
        zero = error.code == ClusterError.CapacityExceeded
    assert_true(zero)
    var unknown = False
    try:
        _ = AcceptancePolicy(Duration(10), Duration(20), UInt32(3), 7)
    except error:
        unknown = error.code == ClusterError.CapacityExceeded
    assert_true(unknown)
