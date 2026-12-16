"""Checked Identity physical byte-floor demand calculator (ZERO library default budgets)."""

from effect import CACHE_LINE_ALIGNMENT
from effect.core.capture import UnsafeAuditedCapture
from .config import (
    IdentityCapacity,
    IdentitySegmentBudget,
    validate_identity_capacities,
)
from .endpoints import (
    IdentityEndpointBudget,
    IdentityEndpointConfig,
    IdentityEndpointDemand,
    query_identity_endpoint_demand,
)
from .errors import IdentityError
from .ffi import (
    CIdentityCapacities,
    CIdentityDemand,
    IDENTITY_OK,
    ffi_identity_query_demand,
)


def _proportional_aligned_extra(
    surplus: Int,
    min_sub_bytes: Int,
    active_min_sum: Int,
    alignment: Int,
) -> Int:
    """Compute overflow-safe proportional surplus share aligned down to `alignment`.
    """
    if min_sub_bytes <= 0 or active_min_sum <= 0 or surplus <= 0:
        return 0
    var share = Int(
        (Int128(surplus) * Int128(min_sub_bytes)) // Int128(active_min_sum)
    )
    return (share // alignment) * alignment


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
    @inline(.always)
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

    def to_budget_for_segment(
        self,
        total_segment_bytes: Int,
        alignment: Int = CACHE_LINE_ALIGNMENT,
    ) raises IdentityError -> IdentitySegmentBudget:
        """Build a checked `IdentitySegmentBudget` for a consumer-chosen segment size.

        Strictly validates `alignment` (power of two `>= required_alignment`) and
        `total_segment_bytes >= min_total_segment_bytes` without silent clamps, preserves
        exact `MemoryPlan` root control + alignment overhead
        (`min_total_segment_bytes - active_min_sum`), and distributes usable surplus
        proportionally across all 6 active sub-partitions aligned down to `alignment`.
        """
        if (
            alignment <= 0
            or (alignment & (alignment - 1)) != 0
            or self.required_alignment <= 0
            or alignment < self.required_alignment
            or self.min_total_segment_bytes < 0
            or self.min_meta_bytes < 0
            or self.min_admission_bytes < 0
            or self.min_crypto_bytes < 0
            or self.min_invocations_bytes < 0
            or self.min_security_records_bytes < 0
            or self.min_records_bytes < 0
        ):
            raise IdentityError.configuration()
        if total_segment_bytes < self.min_total_segment_bytes:
            raise IdentityError.from_status(IdentityError.MemoryBudget)
        var surplus = total_segment_bytes - self.min_total_segment_bytes
        var active_min_sum_128 = (
            Int128(self.min_meta_bytes)
            + Int128(self.min_admission_bytes)
            + Int128(self.min_crypto_bytes)
            + Int128(self.min_invocations_bytes)
            + Int128(self.min_security_records_bytes)
            + Int128(self.min_records_bytes)
        )
        if active_min_sum_128 > Int128(self.min_total_segment_bytes):
            raise IdentityError.from_status(IdentityError.MemoryBudget)
        var active_min_sum = Int(active_min_sum_128)
        var extra_meta = _proportional_aligned_extra(
            surplus, self.min_meta_bytes, active_min_sum, alignment
        )
        var extra_admission = _proportional_aligned_extra(
            surplus, self.min_admission_bytes, active_min_sum, alignment
        )
        var extra_crypto = _proportional_aligned_extra(
            surplus, self.min_crypto_bytes, active_min_sum, alignment
        )
        var extra_invocations = _proportional_aligned_extra(
            surplus, self.min_invocations_bytes, active_min_sum, alignment
        )
        var extra_security_records = _proportional_aligned_extra(
            surplus, self.min_security_records_bytes, active_min_sum, alignment
        )
        var extra_records = _proportional_aligned_extra(
            surplus, self.min_records_bytes, active_min_sum, alignment
        )
        var used_extra = (
            extra_meta
            + extra_admission
            + extra_crypto
            + extra_invocations
            + extra_security_records
            + extra_records
        )
        if used_extra > surplus:
            raise IdentityError.from_status(IdentityError.MemoryBudget)
        var meta_bytes = self.min_meta_bytes + extra_meta
        var admission_bytes = self.min_admission_bytes + extra_admission
        var crypto_bytes = self.min_crypto_bytes + extra_crypto
        var invocations_bytes = self.min_invocations_bytes + extra_invocations
        var security_records_bytes = (
            self.min_security_records_bytes + extra_security_records
        )
        var records_bytes = self.min_records_bytes + extra_records
        var sub_partition_sum = (
            meta_bytes
            + admission_bytes
            + crypto_bytes
            + invocations_bytes
            + security_records_bytes
            + records_bytes
        )
        if sub_partition_sum > total_segment_bytes:
            raise IdentityError.from_status(IdentityError.MemoryBudget)
        return IdentitySegmentBudget(
            total_segment_bytes,
            alignment,
            meta_bytes,
            admission_bytes,
            crypto_bytes,
            invocations_bytes,
            security_records_bytes,
            records_bytes,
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
