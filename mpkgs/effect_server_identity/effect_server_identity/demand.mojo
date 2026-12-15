"""Checked Identity physical byte-floor demand calculator (ZERO library default budgets)."""

from effect.core.capture import UnsafeAuditedCapture
from .config import (
    IdentityCapacity,
    IdentitySegmentBudget,
    validate_identity_capacities,
)
from .errors import IdentityError
from .ffi import (
    CIdentityCapacities,
    CIdentityDemand,
    IDENTITY_OK,
    ffi_identity_query_demand,
)


@fieldwise_init
struct IdentityDemand(
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    """Exact minimum physical byte floors across all 6 disjoint Identity partitions.
    """

    var required_alignment: Int
    var min_total_segment_bytes: Int
    var min_meta_bytes: Int
    var min_admission_bytes: Int
    var min_crypto_bytes: Int
    var min_invocations_bytes: Int
    var min_security_records_bytes: Int
    var min_records_bytes: Int

    @staticmethod
    def audit_capture():
        pass

    def to_budget(
        self, extra_headroom_bytes: Int = 0
    ) raises IdentityError -> IdentitySegmentBudget:
        """Build a consumer-chosen `IdentitySegmentBudget` from queried exact floors + explicit headroom.
        """
        if extra_headroom_bytes < 0:
            raise IdentityError.configuration()
        return IdentitySegmentBudget(
            self.min_total_segment_bytes + extra_headroom_bytes,
            self.required_alignment,
            self.min_meta_bytes,
            self.min_admission_bytes,
            self.min_crypto_bytes,
            self.min_invocations_bytes,
            self.min_security_records_bytes,
            self.min_records_bytes,
        )


def query_identity_demand(
    capacities: IdentityCapacity,
) raises IdentityError -> IdentityDemand:
    """Query exact checked Rust byte floors across all 6 Identity partitions (`effect_identity_query_demand`).

    Refuses invalid capacities (including zero fields, `scope_payload_bytes < 32`,
    or `password_workers > max_blocking_threads`) with a typed `IdentityError`.
    """
    if not validate_identity_capacities(capacities):
        raise IdentityError.invalid()
    var raw = CIdentityDemand.zeroed()
    var st = ffi_identity_query_demand(
        CIdentityCapacities.from_config(capacities), raw
    )
    if st != IDENTITY_OK:
        raise IdentityError.from_status(st)
    return IdentityDemand(
        Int(raw.required_alignment),
        Int(raw.min_total_segment_bytes),
        Int(raw.min_meta_bytes),
        Int(raw.min_admission_bytes),
        Int(raw.min_crypto_bytes),
        Int(raw.min_invocations_bytes),
        Int(raw.min_security_records_bytes),
        Int(raw.min_records_bytes),
    )
