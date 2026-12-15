"""Concrete C-ABI export verifying Mojo `effect_server_identity` + Rust bridge linkage."""

from effect import CACHE_LINE_ALIGNMENT
from effect_server_identity import (
    IdentityCapacity,
    assert_identity_c_abi_layouts,
    query_identity_demand,
)


@export("effect_server_identity_native_demand_smoke")
def native_identity_demand_smoke(password_workers: UInt32) abi("C") -> Int32:
    """Return 1 when C-ABI layout locks and Rust identity demand query succeed, 0 on error.
    """
    assert_identity_c_abi_layouts()
    if password_workers == UInt32(0):
        return Int32(0)
    var cap = IdentityCapacity(
        workflow_admission=UInt32(8),
        password_workers=password_workers,
        password_managers=UInt32(8),
        max_blocking_threads=password_workers + UInt32(2),
        invocations=UInt32(8),
        security_records_per_invocation=UInt32(4),
        security_record_bytes=UInt32(16384),
        record_operations=UInt32(8),
        record_bytes=UInt32(16384),
        challenge_capacity=UInt32(16),
        scope_payload_bytes=UInt32(1024),
        result_text_bytes=UInt32(4096),
        grants_per_admitted_lane=UInt32(4),
    )
    try:
        var demand = query_identity_demand(cap)
        if (
            demand.min_total_segment_bytes > 0
            and demand.required_alignment >= CACHE_LINE_ALIGNMENT
            and demand.min_meta_bytes > 0
            and demand.min_admission_bytes > 0
            and demand.min_crypto_bytes > 0
            and demand.min_invocations_bytes > 0
            and demand.min_security_records_bytes > 0
            and demand.min_records_bytes > 0
        ):
            return Int32(1)
        return Int32(0)
    except:
        return Int32(0)
