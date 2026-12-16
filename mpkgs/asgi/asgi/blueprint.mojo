"""Compile-time dedicated memory segment blueprint proofs ("Pit of Success").

Validates whole-program budget arithmetic, power-of-two alignments, pairwise
non-aliasing of dedicated segment tags, Rust sub-partition sum containment, and
Mojo driver slot-layout sufficiency at compile time before a single byte is allocated.
"""

from std.builtin.tuple import __TupleLike
from std.sys import align_of, size_of
from effect import CACHE_LINE_ALIGNMENT, HasMemory, RawEffectOperation
from effect.core.capture import UnsafeAuditedCapture


def _is_pow2(n: Int) -> Bool:
    return n > 0 and (n & (n - 1)) == 0


struct MemoryBudgetBlueprint[
    TotalRootBytes: Int,
    RootAlignment: Int,
    RustTag: AnyType,
    RustBytes: Int,
    DriverTag: AnyType,
    DriverBytes: Int,
    PayloadTag: AnyType,
    PayloadBytes: Int,
    CleanupTag: AnyType,
    CleanupBytes: Int,
    ComputeTag: AnyType,
    ComputeBytes: Int,
    AppTag: AnyType,
    AppBytes: Int,
](Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture):
    """Compile-time proof that every dedicated segment is aligned, distinct, and within root.
    """

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self):
        comptime assert _is_pow2(
            Self.RootAlignment
        ), "Root alignment must be a power of two"
        comptime assert (
            Self.RootAlignment >= CACHE_LINE_ALIGNMENT
        ), "Root alignment must be at least CACHE_LINE_ALIGNMENT"
        comptime assert (
            Self.RustBytes > 0
            and Self.DriverBytes > 0
            and Self.PayloadBytes > 0
            and Self.CleanupBytes > 0
            and Self.ComputeBytes >= 0
            and Self.AppBytes >= 0
        ), "Dedicated core segments must have positive byte caps"
        comptime assert (
            Self.RustBytes
            + Self.DriverBytes
            + Self.PayloadBytes
            + Self.CleanupBytes
            + Self.ComputeBytes
            + Self.AppBytes
            <= Self.TotalRootBytes
        ), "Dedicated segment sum exceeds whole-program root budget"
        # Pairwise distinct segment tags — accidental region aliasing cannot compile.
        comptime assert (
            Self.RustTag != Self.DriverTag
            and Self.RustTag != Self.PayloadTag
            and Self.RustTag != Self.CleanupTag
            and Self.RustTag != Self.ComputeTag
            and Self.RustTag != Self.AppTag
            and Self.DriverTag != Self.PayloadTag
            and Self.DriverTag != Self.CleanupTag
            and Self.DriverTag != Self.ComputeTag
            and Self.DriverTag != Self.AppTag
            and Self.PayloadTag != Self.CleanupTag
            and Self.PayloadTag != Self.ComputeTag
            and Self.PayloadTag != Self.AppTag
            and Self.CleanupTag != Self.ComputeTag
            and Self.CleanupTag != Self.AppTag
            and Self.ComputeTag != Self.AppTag
        ), "Dedicated memory segment tags must be pairwise distinct"

    @staticmethod
    def verify_driver_slot_layout[
        E: Movable & Deinitable,
        R: HasMemory & Deinitable,
        driver_slot_bytes: Int,
        driver_slot_alignment: Int,
    ]():
        """Prove at compile time that AsgiDriverSegment slots fit RawEffectOperation[NoneType, E, R].
        """
        _ = Self()
        comptime assert _is_pow2(
            driver_slot_alignment
        ), "Driver slot alignment must be power of two"
        comptime assert (
            driver_slot_alignment <= Self.RootAlignment
        ), "Driver slot alignment cannot exceed root alignment"
        comptime Op = RawEffectOperation[NoneType, E, R]
        comptime assert driver_slot_bytes >= size_of[Op](), (
            "AsgiDriverSegment slot_bytes is too small for"
            " RawEffectOperation[NoneType, E, R]"
        )
        comptime assert driver_slot_alignment >= align_of[Op](), (
            "AsgiDriverSegment alignment is smaller than"
            " RawEffectOperation[NoneType, E, R]"
        )

    @staticmethod
    def verify_rust_subpartitions[
        host_meta_bytes: Int,
        tokio_bytes: Int,
        requests_bytes: Int,
        bodies_bytes: Int,
        websocket_bytes: Int,
        bridge_bytes: Int,
        optional_process_bytes: Int,
    ]():
        """Prove at compile time that the 7 disjoint Rust sub-partitions fit inside RustBytes.
        """
        _ = Self()
        comptime assert (
            host_meta_bytes > 0
            and tokio_bytes > 0
            and requests_bytes > 0
            and bodies_bytes > 0
            and websocket_bytes > 0
            and bridge_bytes > 0
            and optional_process_bytes >= 0
        ), "Every active Rust sub-partition must have a positive cap"
        comptime assert (
            host_meta_bytes
            + tokio_bytes
            + requests_bytes
            + bodies_bytes
            + websocket_bytes
            + bridge_bytes
            + optional_process_bytes
            <= Self.RustBytes
        ), "Rust sub-partition sum exceeds dedicated RustServerSegment cap"


trait SegmentSpec:
    """Compile-time dedicated memory segment declaration (`TagType`, `ByteCap`).
    """

    comptime TagType: AnyType
    comptime ByteCap: Int


struct SegmentDecl[Tag: AnyType, Bytes: Int](
    Copyable, ImplicitlyCopyable, Movable, SegmentSpec, UnsafeAuditedCapture
):
    """Binds a compile-time `Region[Tag]` type to its consumer-assigned byte cap.
    """

    comptime TagType = Self.Tag
    comptime ByteCap = Self.Bytes

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass


def _sum_segment_specs[Segments: __TupleLike]() -> Int:
    comptime entries = TypeList[Trait=AnyType, Segments.__element_types]()
    var total = 0
    comptime for i in range(len(entries)):
        comptime if conforms_to(entries[i], SegmentSpec):
            total += entries[i].ByteCap
    return total


struct ProgramBudgetProof[
    TotalRootBytes: Int,
    RootAlignment: Int,
    Segments: __TupleLike,
](Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture):
    """Composable N-segment compile-time proof across arbitrary sibling packages.

    Proves power-of-two root alignment (>= 64), non-negative segment caps, pairwise
    distinct `Region[Tag]` types (making region aliasing impossible to compile), and
    exact total containment (`sum(ByteCap) <= TotalRootBytes`).
    """

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self):
        comptime assert _is_pow2(
            Self.RootAlignment
        ), "Root alignment must be a power of two"
        comptime assert (
            Self.RootAlignment >= CACHE_LINE_ALIGNMENT
        ), "Root alignment must be at least CACHE_LINE_ALIGNMENT"
        comptime entries = TypeList[
            Trait=AnyType, Self.Segments.__element_types
        ]()
        comptime n = len(entries)
        comptime assert (
            n > 0
        ), "ProgramBudgetProof requires at least one SegmentDecl"
        comptime for i in range(n):
            comptime assert conforms_to(entries[i], SegmentSpec), (
                "Every ProgramBudgetProof element must be a SegmentDecl[Tag,"
                " Bytes]"
            )
            comptime if conforms_to(entries[i], SegmentSpec):
                comptime cap_i = entries[i].ByteCap
                comptime assert cap_i >= 0, "Segment cap must be non-negative"
                comptime for j in range(i + 1, n):
                    comptime if conforms_to(entries[j], SegmentSpec):
                        comptime assert (
                            entries[i].TagType != entries[j].TagType
                        ), (
                            "Dedicated memory segment tags must be pairwise"
                            " distinct"
                        )
        comptime assert (
            _sum_segment_specs[Self.Segments]() <= Self.TotalRootBytes
        ), "Dedicated segment sum exceeds whole-program root budget"
