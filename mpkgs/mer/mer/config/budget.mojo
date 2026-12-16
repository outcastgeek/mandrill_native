"""Compile-time `MerBudgetProof`, consumer-owned `MerSegmentPlan`, carving, demand validation, and 0-leak verification.

Enforces zero magic numbers, zero silent clamps, and zero library-invented default byte sizes:
- All 11 application segment tags + 2 executable-root `ProgramAllocator` tags are pairwise distinct.
- Disabled optional extensions declare `0` bytes in `ProgramBudgetProof`, occupy `NoneType` (0 bytes)
  in `MerSegments[Extensions]`, and carve zero partitions at startup.
- Every active segment cap, slot geometry, and alignment comes strictly from the consumer and is
  validated against exact `PreparedMemory.storage_bytes` geometry and upstream Rust `query_*_demand`
  floors with zero silent overrides.
"""

from std.builtin.rebind import rebind_var
from std.math import align_up
from std.sys import align_of, size_of
from effect import (
    CACHE_LINE_ALIGNMENT,
    HasMemory,
    MemoryError,
    MemoryPlan,
    Partition,
    PreparedMemory,
    RawEffectOperation,
    RegionKey,
    SealedPlan,
)
from effect.core.capture import UnsafeAuditedCapture
from asgi import (
    AsgiHostCapacities,
    AsgiRustDemand,
    AsgiTokioConfig,
    ProgramBudgetProof,
    SegmentDecl,
    query_rust_demand,
)
from effect_tracing import TracingCapacity, TracingDemand, query_tracing_demand
from effect_otel import OtelCapacity, OtelDemand, query_otel_demand
from effect_sql import SqlCapacities, SqlDemand, query_sql_demand
from effect_server_identity import (
    IdentityCapacity,
    IdentityDemand,
    query_identity_demand,
)
from effect_server_web import WebCapacities, WebDemand, query_web_demand
from .actions import static_str_eq
from .extensions import (
    MER_CACHE_SEG_MASK,
    MER_EXT_IDENTITY,
    MER_EXT_OTEL,
    MER_EXT_SQL,
    MER_EXT_TRACING,
    MER_WEB_SEG_MASK,
    ext_needs_cache_seg,
    ext_needs_identity_seg,
    ext_needs_otel_seg,
    ext_needs_sql_seg,
    ext_needs_tracing_seg,
    ext_needs_web_seg,
    validate_extension_dependencies,
)


# ---------------------------------------------------------------------------
# 0. Authoritative Binary Byte-Unit Constants (IEC 80000-13) & Rust Floors
# ---------------------------------------------------------------------------

comptime KB: Int = 1024
comptime MB: Int = 1024 * 1024
comptime GB: Int = 1024 * 1024 * 1024


trait MerRustFloors:
    """Compile-time Rust `.a` baseline memory floors probed at Zig build time.

    Implemented by generated `ProbedRustFloors` (`native_build/probe_rust_floors.c`) on host
    targets and `UnprobedRustFloors` for portable `.mojoc` builds and cross-compilation.
    """

    comptime HAS_PROBED_FLOORS: Bool
    comptime MIN_SERVER_BASE_BYTES: Int
    comptime MIN_SERVER_WS_DELTA_BYTES: Int
    comptime REQUIRED_SERVER_ALIGN: Int
    comptime MIN_TRACING_BASE_BYTES: Int
    comptime REQUIRED_TRACING_ALIGN: Int
    comptime MIN_OTEL_BASE_BYTES: Int
    comptime REQUIRED_OTEL_ALIGN: Int
    comptime MIN_SQL_BASE_BYTES: Int
    comptime REQUIRED_SQL_ALIGN: Int
    comptime MIN_IDENTITY_BASE_BYTES: Int
    comptime REQUIRED_IDENTITY_ALIGN: Int
    comptime MIN_WEB_BASE_BYTES: Int
    comptime REQUIRED_WEB_ALIGN: Int


struct UnprobedRustFloors(Copyable, ImplicitlyCopyable, MerRustFloors, Movable):
    """Fallback `MerRustFloors` for portable `mer.mojoc` packages and cross-compilation.

    With `HAS_PROBED_FLOORS == False`, compile-time Rust floor checks defer cleanly to exact
    startup `query_*_demand` enforcement across all active bridges (zero silent clamps).
    """

    comptime HAS_PROBED_FLOORS: Bool = False
    comptime MIN_SERVER_BASE_BYTES: Int = 0
    comptime MIN_SERVER_WS_DELTA_BYTES: Int = 0
    comptime REQUIRED_SERVER_ALIGN: Int = CACHE_LINE_ALIGNMENT
    comptime MIN_TRACING_BASE_BYTES: Int = 0
    comptime REQUIRED_TRACING_ALIGN: Int = CACHE_LINE_ALIGNMENT
    comptime MIN_OTEL_BASE_BYTES: Int = 0
    comptime REQUIRED_OTEL_ALIGN: Int = CACHE_LINE_ALIGNMENT
    comptime MIN_SQL_BASE_BYTES: Int = 0
    comptime REQUIRED_SQL_ALIGN: Int = CACHE_LINE_ALIGNMENT
    comptime MIN_IDENTITY_BASE_BYTES: Int = 0
    comptime REQUIRED_IDENTITY_ALIGN: Int = CACHE_LINE_ALIGNMENT
    comptime MIN_WEB_BASE_BYTES: Int = 0
    comptime REQUIRED_WEB_ALIGN: Int = CACHE_LINE_ALIGNMENT


# ---------------------------------------------------------------------------
# 1. Pairwise Distinct Segment Tags (11 Application + 2 Executable-Root)
# ---------------------------------------------------------------------------


struct MerAsgiRustSeg:
    """Core Segment 1: ASGI Rust host + Tokio + requests/bodies/WS/bridge."""

    pass


struct MerAsgiDriverSeg:
    """Core Segment 2: Mojo ASGI effect driver frames."""

    pass


struct MerAsgiPayloadSeg:
    """Core Segment 3: Mojo zero-copy AsgiBytes + effect_html pages + SSE frames.
    """

    pass


struct MerAsgiCleanupSeg:
    """Core Segment 4: Mojo cancellation & teardown frames."""

    pass


struct MerTracingSeg:
    """Optional Segment 5: `mpkgs/effect_tracing` Rust spans/logs/controls."""

    pass


struct MerOtelSeg:
    """Optional Segment 6: `mpkgs/effect_otel` signals/metrics/carriers/export/lifecycle/shutdown.
    """

    pass


struct MerSqlSeg:
    """Optional Segment 7: `mpkgs/effect_sql` 7-partition SQL/Turso memory."""

    pass


struct MerIdentitySeg:
    """Optional Segment 8: `mpkgs/effect_server_identity` 6-partition auth/crypto/zeroed records.
    """

    pass


struct MerWebSeg:
    """Optional Segment 9: `mpkgs/effect_server_web` `web.host_ext` + `web.prometheus_out`.
    """

    pass


struct MerCacheSeg:
    """Optional Segment 10: Pure-Mojo OutputCache, Cache, RateLimiter, Availability, Locale, Dashboard.
    """

    pass


struct MerControlSeg:
    """Core Segment 11: Mojo PreparedMemory for shared services, runtime/SQL/Identity/Web control frames.
    """

    pass


struct MerProcessAllocSeg:
    """Executable-root segment: consumer-funded Rust `ProgramAllocator` + AWS-LC backing.
    """

    pass


struct MerProcessAllocCtrlSeg:
    """Executable-root control slot pinning `_FfiSegmentBridgeCtx` for `MerProcessAllocSeg`.
    """

    pass


# ---------------------------------------------------------------------------
# 2. Internal Pure Helpers
# ---------------------------------------------------------------------------


@inline(.always)
def _is_pow2(n: Int) -> Bool:
    return n > 0 and (n & (n - 1)) == 0


@inline(.always)
def _rebind_budget_ref[
    In: AnyType, //, Out: AnyType, o: Origin
](ref target: In) -> ref[o] Out:
    comptime assert (
        Out == In
    ), "conditional MerSegments projection type mismatch"
    return Pointer[Out, o](unsafe_from_address=Int(Pointer(to=target)))[]


def _memory_errors_equal(a: MemoryError, b: MemoryError) -> Bool:
    return (
        a.code == b.code
        and a.requested == b.requested
        and a.available == b.available
        and a.resource == b.resource
        and a.control == b.control
        and a.key == b.key
        and a.region == b.region
    )


# ---------------------------------------------------------------------------
# 3. Typed Budget Error Domain (`MerBudgetError`)
# ---------------------------------------------------------------------------


struct MerBudgetError(
    Copyable, Equatable, Movable, UnsafeAuditedCapture, Writable
):
    """Typed memory-budget configuration, demand, carving, or layout refusal (zero silent clamps).
    """

    comptime InvalidLayout: Int = 1
    comptime SegmentUnderDemand: Int = 2
    comptime TotalBudgetExceeded: Int = 3
    comptime Memory: Int = 4
    comptime DemandQueryFailed: Int = 5

    var kind: Int
    var segment_name: StaticString
    var configured_bytes: Int
    var required_bytes: Int
    var memory_error: Optional[MemoryError]
    var detail: StaticString

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        kind: Int,
        segment_name: StaticString = StaticString(""),
        configured_bytes: Int = 0,
        required_bytes: Int = 0,
        var memory_error: Optional[MemoryError] = None,
        detail: StaticString = StaticString(""),
    ):
        self.kind = kind
        self.segment_name = segment_name
        self.configured_bytes = configured_bytes
        self.required_bytes = required_bytes
        self.memory_error = memory_error^
        self.detail = detail

    def __init__(out self, *, copy: Self):
        self.kind = copy.kind
        self.segment_name = copy.segment_name
        self.configured_bytes = copy.configured_bytes
        self.required_bytes = copy.required_bytes
        var mem_copy: Optional[MemoryError] = None
        if case .some(ref me) = copy.memory_error:
            mem_copy = me.copy()
        self.memory_error = mem_copy^
        self.detail = copy.detail

    @staticmethod
    def invalid_layout(
        detail: StaticString = StaticString(""),
        segment_name: StaticString = StaticString(""),
    ) -> Self:
        return Self(
            Self.InvalidLayout,
            segment_name=segment_name,
            detail=detail,
        )

    @staticmethod
    def segment_under_demand(
        segment_name: StaticString,
        configured_bytes: Int,
        required_bytes: Int,
    ) -> Self:
        return Self(
            Self.SegmentUnderDemand,
            segment_name=segment_name,
            configured_bytes=configured_bytes,
            required_bytes=required_bytes,
        )

    @staticmethod
    def total_budget_exceeded(
        configured_bytes: Int,
        required_bytes: Int,
    ) -> Self:
        return Self(
            Self.TotalBudgetExceeded,
            segment_name=StaticString("root"),
            configured_bytes=configured_bytes,
            required_bytes=required_bytes,
        )

    @staticmethod
    def from_memory(
        err: MemoryError,
        segment_name: StaticString = StaticString(""),
    ) -> Self:
        return Self(
            Self.Memory,
            segment_name=segment_name,
            configured_bytes=err.available,
            required_bytes=err.requested,
            memory_error=err.copy(),
        )

    @staticmethod
    def memory(
        err: MemoryError,
        segment_name: StaticString = StaticString(""),
    ) -> Self:
        return Self.from_memory(err, segment_name=segment_name)

    @staticmethod
    def demand_query_failed(
        segment_name: StaticString,
        detail: StaticString = StaticString(""),
    ) -> Self:
        return Self(
            Self.DemandQueryFailed,
            segment_name=segment_name,
            detail=detail,
        )

    def is_invalid_layout(self) -> Bool:
        return self.kind == Self.InvalidLayout

    def is_segment_under_demand(self) -> Bool:
        return self.kind == Self.SegmentUnderDemand

    def is_total_budget_exceeded(self) -> Bool:
        return self.kind == Self.TotalBudgetExceeded

    def is_memory(self) -> Bool:
        return self.kind == Self.Memory

    def is_demand_query_failed(self) -> Bool:
        return self.kind == Self.DemandQueryFailed

    def memory_cause(self) -> Optional[MemoryError]:
        if case .some(ref me) = self.memory_error:
            return me.copy()
        return None

    def __eq__(self, other: Self) -> Bool:
        if (
            self.kind != other.kind
            or not static_str_eq(self.segment_name, other.segment_name)
            or self.configured_bytes != other.configured_bytes
            or self.required_bytes != other.required_bytes
            or not static_str_eq(self.detail, other.detail)
        ):
            return False
        if case .some(ref left) = self.memory_error:
            if case .some(ref right) = other.memory_error:
                return _memory_errors_equal(left, right)
            return False
        return not Bool(other.memory_error)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.InvalidLayout:
            writer.write(
                "MerBudgetError.InvalidLayout(segment=",
                self.segment_name,
                ", detail=",
                self.detail,
                ")",
            )
        elif self.kind == Self.SegmentUnderDemand:
            writer.write(
                "MerBudgetError.SegmentUnderDemand(segment=",
                self.segment_name,
                ", configured=",
                self.configured_bytes,
                ", required=",
                self.required_bytes,
                ")",
            )
        elif self.kind == Self.TotalBudgetExceeded:
            writer.write(
                "MerBudgetError.TotalBudgetExceeded(configured=",
                self.configured_bytes,
                ", required=",
                self.required_bytes,
                ")",
            )
        elif self.kind == Self.Memory:
            writer.write("MerBudgetError.Memory(segment=", self.segment_name)
            if case .some(ref me) = self.memory_error:
                writer.write(", error=", me)
            writer.write(")")
        else:
            writer.write(
                "MerBudgetError.DemandQueryFailed(segment=",
                self.segment_name,
                ", detail=",
                self.detail,
                ")",
            )

    def write_repr_to(self, mut writer: Some[Writer]):
        self.write_to(writer)


# ---------------------------------------------------------------------------
# 4. Compile-Time Whole-Program Budget Proof (`MerBudgetProof`)
# ---------------------------------------------------------------------------


struct MerBudgetProof[
    Extensions: UInt32,
    TotalRootBytes: Int,
    RootAlignment: Int,
    AsgiRustBytes: Int,
    DriverBytes: Int,
    PayloadBytes: Int,
    CleanupBytes: Int,
    ControlBytes: Int,
    TracingBytes: Int = 0,
    OtelBytes: Int = 0,
    SqlBytes: Int = 0,
    IdentityBytes: Int = 0,
    WebBytes: Int = 0,
    CacheBytes: Int = 0,
    ProcessAllocBytes: Int = 0,
    ProcessAllocCtrlBytes: Int = 0,
](Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture):
    """Compile-time proof over all 13 `Mer*Seg` partitions with zero bytes for disabled extensions.
    """

    comptime Proof = ProgramBudgetProof[
        Self.TotalRootBytes,
        Self.RootAlignment,
        Tuple[
            SegmentDecl[MerAsgiRustSeg, Self.AsgiRustBytes],
            SegmentDecl[MerAsgiDriverSeg, Self.DriverBytes],
            SegmentDecl[MerAsgiPayloadSeg, Self.PayloadBytes],
            SegmentDecl[MerAsgiCleanupSeg, Self.CleanupBytes],
            SegmentDecl[
                MerTracingSeg,
                Self.TracingBytes if ext_needs_tracing_seg(
                    Self.Extensions
                ) else 0,
            ],
            SegmentDecl[
                MerOtelSeg,
                Self.OtelBytes if ext_needs_otel_seg(Self.Extensions) else 0,
            ],
            SegmentDecl[
                MerSqlSeg,
                Self.SqlBytes if ext_needs_sql_seg(Self.Extensions) else 0,
            ],
            SegmentDecl[
                MerIdentitySeg,
                Self.IdentityBytes if ext_needs_identity_seg(
                    Self.Extensions
                ) else 0,
            ],
            SegmentDecl[
                MerWebSeg,
                Self.WebBytes if ext_needs_web_seg(Self.Extensions) else 0,
            ],
            SegmentDecl[
                MerCacheSeg,
                Self.CacheBytes if ext_needs_cache_seg(Self.Extensions) else 0,
            ],
            SegmentDecl[MerControlSeg, Self.ControlBytes],
            SegmentDecl[MerProcessAllocSeg, Self.ProcessAllocBytes],
            SegmentDecl[MerProcessAllocCtrlSeg, Self.ProcessAllocCtrlBytes],
        ],
    ]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self):
        validate_extension_dependencies[Self.Extensions]()

        comptime assert (
            Self.AsgiRustBytes > 0
            and Self.DriverBytes > 0
            and Self.PayloadBytes > 0
            and Self.CleanupBytes > 0
            and Self.ControlBytes > 0
        ), "All 5 core Mer segments must have strictly positive byte caps"

        comptime if ext_needs_tracing_seg(Self.Extensions):
            comptime assert (
                Self.TracingBytes > 0
            ), "TracingBytes must be > 0 when MER_EXT_TRACING is enabled"
        else:
            comptime assert (
                Self.TracingBytes == 0
            ), "TracingBytes must be == 0 when MER_EXT_TRACING is disabled"

        comptime if ext_needs_otel_seg(Self.Extensions):
            comptime assert (
                Self.OtelBytes > 0
            ), "OtelBytes must be > 0 when MER_EXT_OTEL is enabled"
        else:
            comptime assert (
                Self.OtelBytes == 0
            ), "OtelBytes must be == 0 when MER_EXT_OTEL is disabled"

        comptime if ext_needs_sql_seg(Self.Extensions):
            comptime assert (
                Self.SqlBytes > 0
            ), "SqlBytes must be > 0 when MER_EXT_SQL is enabled"
        else:
            comptime assert (
                Self.SqlBytes == 0
            ), "SqlBytes must be == 0 when MER_EXT_SQL is disabled"

        comptime if ext_needs_identity_seg(Self.Extensions):
            comptime assert (
                Self.IdentityBytes > 0
            ), "IdentityBytes must be > 0 when MER_EXT_IDENTITY is enabled"
        else:
            comptime assert (
                Self.IdentityBytes == 0
            ), "IdentityBytes must be == 0 when MER_EXT_IDENTITY is disabled"

        comptime if ext_needs_web_seg(Self.Extensions):
            comptime assert Self.WebBytes > 0, (
                "WebBytes must be > 0 when MER_EXT_WEB_SECURITY or"
                " MER_EXT_PROMETHEUS is enabled"
            )
        else:
            comptime assert (
                Self.WebBytes == 0
            ), "WebBytes must be == 0 when web extensions are disabled"

        comptime if ext_needs_cache_seg(Self.Extensions):
            comptime assert Self.CacheBytes > 0, (
                "CacheBytes must be > 0 when cache-segment extensions are"
                " enabled"
            )
        else:
            comptime assert Self.CacheBytes == 0, (
                "CacheBytes must be == 0 when cache-segment extensions are"
                " disabled"
            )

        comptime assert (
            Self.ProcessAllocBytes >= 0 and Self.ProcessAllocCtrlBytes >= 0
        ), "ProcessAllocBytes and ProcessAllocCtrlBytes must be non-negative"
        comptime assert (Self.ProcessAllocCtrlBytes > 0) == (
            Self.ProcessAllocBytes > 0
        ), "ProcessAllocCtrlBytes must be > 0 iff ProcessAllocBytes > 0"

        _ = Self.Proof()

    @staticmethod
    def verify_driver_slot_layout[
        E: Movable & Deinitable,
        R: HasMemory & Deinitable,
        driver_slot_bytes: Int,
        driver_slot_alignment: Int,
    ]():
        """Prove at compile time that `MerAsgiDriverSeg` slots fit `RawEffectOperation[NoneType, E, R]`.
        """
        _ = Self()
        comptime assert _is_pow2(
            driver_slot_alignment
        ), "Driver slot alignment must be a power of two"
        comptime assert (
            driver_slot_alignment <= Self.RootAlignment
        ), "Driver slot alignment cannot exceed RootAlignment"
        comptime Op = RawEffectOperation[NoneType, E, R]
        comptime assert driver_slot_bytes >= size_of[Op](), (
            "MerAsgiDriverSeg driver_slot_bytes is too small for"
            " RawEffectOperation[NoneType, E, R]"
        )
        comptime assert driver_slot_alignment >= align_of[Op](), (
            "MerAsgiDriverSeg driver_slot_alignment is smaller than"
            " align_of[RawEffectOperation[NoneType, E, R]]"
        )

    @staticmethod
    def total_assigned_bytes() -> Int:
        """Return exact compile-time sum of all active segment byte caps."""
        _ = Self()
        var total = (
            Self.AsgiRustBytes
            + Self.DriverBytes
            + Self.PayloadBytes
            + Self.CleanupBytes
            + Self.ControlBytes
            + Self.ProcessAllocBytes
            + Self.ProcessAllocCtrlBytes
        )
        comptime if ext_needs_tracing_seg(Self.Extensions):
            total += Self.TracingBytes
        comptime if ext_needs_otel_seg(Self.Extensions):
            total += Self.OtelBytes
        comptime if ext_needs_sql_seg(Self.Extensions):
            total += Self.SqlBytes
        comptime if ext_needs_identity_seg(Self.Extensions):
            total += Self.IdentityBytes
        comptime if ext_needs_web_seg(Self.Extensions):
            total += Self.WebBytes
        comptime if ext_needs_cache_seg(Self.Extensions):
            total += Self.CacheBytes
        return total


# ---------------------------------------------------------------------------
# 5. Consumer-Chosen Slot Layout & Segment Plan (Zero Defaults / Zero Clamps)
# ---------------------------------------------------------------------------


struct MerSlotLayout(
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    """Consumer-chosen slot counts and slot byte widths for all Mojo slotted segments.
    """

    var driver_slots: Int
    var driver_slot_bytes: Int
    var payload_slots: Int
    var payload_slot_bytes: Int
    var cleanup_slots: Int
    var cleanup_slot_bytes: Int
    var control_slots: Int
    var control_slot_bytes: Int
    var cache_slots: Int
    var cache_slot_bytes: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        driver_slots: Int,
        driver_slot_bytes: Int,
        payload_slots: Int,
        payload_slot_bytes: Int,
        cleanup_slots: Int,
        cleanup_slot_bytes: Int,
        control_slots: Int,
        control_slot_bytes: Int,
        cache_slots: Int = 0,
        cache_slot_bytes: Int = 0,
    ):
        self.driver_slots = driver_slots
        self.driver_slot_bytes = driver_slot_bytes
        self.payload_slots = payload_slots
        self.payload_slot_bytes = payload_slot_bytes
        self.cleanup_slots = cleanup_slots
        self.cleanup_slot_bytes = cleanup_slot_bytes
        self.control_slots = control_slots
        self.control_slot_bytes = control_slot_bytes
        self.cache_slots = cache_slots
        self.cache_slot_bytes = cache_slot_bytes

    def validate[Extensions: UInt32](self) raises MerBudgetError:
        """Strictly validate slot counts and widths for `Extensions` without clamping.
        """
        validate_extension_dependencies[Extensions]()
        if self.driver_slots <= 0 or self.driver_slot_bytes <= 0:
            raise MerBudgetError.invalid_layout(
                StaticString("driver_slots and driver_slot_bytes must be > 0"),
                StaticString("MerAsgiDriverSeg"),
            )
        if self.payload_slots <= 0 or self.payload_slot_bytes <= 0:
            raise MerBudgetError.invalid_layout(
                StaticString(
                    "payload_slots and payload_slot_bytes must be > 0"
                ),
                StaticString("MerAsgiPayloadSeg"),
            )
        if self.cleanup_slots <= 0 or self.cleanup_slot_bytes <= 0:
            raise MerBudgetError.invalid_layout(
                StaticString(
                    "cleanup_slots and cleanup_slot_bytes must be > 0"
                ),
                StaticString("MerAsgiCleanupSeg"),
            )
        if self.control_slots <= 0 or self.control_slot_bytes <= 0:
            raise MerBudgetError.invalid_layout(
                StaticString(
                    "control_slots and control_slot_bytes must be > 0"
                ),
                StaticString("MerControlSeg"),
            )
        comptime if ext_needs_cache_seg(Extensions):
            if self.cache_slots <= 0 or self.cache_slot_bytes <= 0:
                raise MerBudgetError.invalid_layout(
                    StaticString(
                        "cache_slots and cache_slot_bytes must be > 0 when"
                        " cache segment is enabled"
                    ),
                    StaticString("MerCacheSeg"),
                )
        else:
            if self.cache_slots != 0 or self.cache_slot_bytes != 0:
                raise MerBudgetError.invalid_layout(
                    StaticString(
                        "cache_slots and cache_slot_bytes must be == 0 when"
                        " cache segment is disabled"
                    ),
                    StaticString("MerCacheSeg"),
                )


struct MerSegmentPlan(
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    """Complete consumer-supplied root and per-segment byte caps, alignments, and slot layouts.
    """

    var total_root_bytes: Int
    var root_alignment: Int
    var slots: MerSlotLayout

    # Core 5 segment parameters
    var asgi_rust_bytes: Int
    var asgi_rust_alignment: Int
    var driver_alignment: Int
    var payload_alignment: Int
    var cleanup_alignment: Int
    var control_alignment: Int

    # Optional 6 extension segment parameters (0 when disabled)
    var tracing_bytes: Int
    var tracing_alignment: Int
    var otel_bytes: Int
    var otel_alignment: Int
    var sql_bytes: Int
    var sql_alignment: Int
    var identity_bytes: Int
    var identity_alignment: Int
    var web_bytes: Int
    var web_alignment: Int
    var cache_alignment: Int

    # Optional executable-root ProgramAllocator segment parameters (0 when unused)
    var process_alloc_bytes: Int
    var process_alloc_alignment: Int
    var process_alloc_ctrl_bytes: Int
    var process_alloc_ctrl_alignment: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        total_root_bytes: Int,
        root_alignment: Int,
        slots: MerSlotLayout,
        asgi_rust_bytes: Int,
        asgi_rust_alignment: Int,
        driver_alignment: Int,
        payload_alignment: Int,
        cleanup_alignment: Int,
        control_alignment: Int,
        tracing_bytes: Int = 0,
        tracing_alignment: Int = 0,
        otel_bytes: Int = 0,
        otel_alignment: Int = 0,
        sql_bytes: Int = 0,
        sql_alignment: Int = 0,
        identity_bytes: Int = 0,
        identity_alignment: Int = 0,
        web_bytes: Int = 0,
        web_alignment: Int = 0,
        cache_alignment: Int = 0,
        process_alloc_bytes: Int = 0,
        process_alloc_alignment: Int = 0,
        process_alloc_ctrl_bytes: Int = 0,
        process_alloc_ctrl_alignment: Int = 0,
    ):
        self.total_root_bytes = total_root_bytes
        self.root_alignment = root_alignment
        self.slots = slots
        self.asgi_rust_bytes = asgi_rust_bytes
        self.asgi_rust_alignment = asgi_rust_alignment
        self.driver_alignment = driver_alignment
        self.payload_alignment = payload_alignment
        self.cleanup_alignment = cleanup_alignment
        self.control_alignment = control_alignment
        self.tracing_bytes = tracing_bytes
        self.tracing_alignment = tracing_alignment
        self.otel_bytes = otel_bytes
        self.otel_alignment = otel_alignment
        self.sql_bytes = sql_bytes
        self.sql_alignment = sql_alignment
        self.identity_bytes = identity_bytes
        self.identity_alignment = identity_alignment
        self.web_bytes = web_bytes
        self.web_alignment = web_alignment
        self.cache_alignment = cache_alignment
        self.process_alloc_bytes = process_alloc_bytes
        self.process_alloc_alignment = process_alloc_alignment
        self.process_alloc_ctrl_bytes = process_alloc_ctrl_bytes
        self.process_alloc_ctrl_alignment = process_alloc_ctrl_alignment

    def validate[Extensions: UInt32](self) raises MerBudgetError:
        """Validate every alignment, active cap, disabled zero-cap, and exact root containment.
        """
        validate_extension_dependencies[Extensions]()
        if (
            not _is_pow2(self.root_alignment)
            or self.root_alignment < CACHE_LINE_ALIGNMENT
        ):
            raise MerBudgetError.invalid_layout(
                StaticString(
                    "root_alignment must be a power of two >="
                    " CACHE_LINE_ALIGNMENT"
                ),
                StaticString("root"),
            )
        if self.total_root_bytes <= 0:
            raise MerBudgetError.invalid_layout(
                StaticString("total_root_bytes must be > 0"),
                StaticString("root"),
            )

        self.slots.validate[Extensions]()

        if self.asgi_rust_bytes <= 0:
            raise MerBudgetError.invalid_layout(
                StaticString("asgi_rust_bytes must be > 0"),
                StaticString("MerAsgiRustSeg"),
            )
        _validate_seg_alignment(
            self.asgi_rust_alignment,
            self.root_alignment,
            StaticString("MerAsgiRustSeg"),
        )
        _validate_seg_alignment(
            self.driver_alignment,
            self.root_alignment,
            StaticString("MerAsgiDriverSeg"),
        )
        _validate_seg_alignment(
            self.payload_alignment,
            self.root_alignment,
            StaticString("MerAsgiPayloadSeg"),
        )
        _validate_seg_alignment(
            self.cleanup_alignment,
            self.root_alignment,
            StaticString("MerAsgiCleanupSeg"),
        )
        _validate_seg_alignment(
            self.control_alignment,
            self.root_alignment,
            StaticString("MerControlSeg"),
        )

        comptime if ext_needs_tracing_seg(Extensions):
            if self.tracing_bytes <= 0:
                raise MerBudgetError.invalid_layout(
                    StaticString("tracing_bytes must be > 0"),
                    StaticString("MerTracingSeg"),
                )
            _validate_seg_alignment(
                self.tracing_alignment,
                self.root_alignment,
                StaticString("MerTracingSeg"),
            )
        else:
            if self.tracing_bytes != 0 or self.tracing_alignment != 0:
                raise MerBudgetError.invalid_layout(
                    StaticString(
                        "disabled MerTracingSeg must have zero bytes and"
                        " alignment"
                    ),
                    StaticString("MerTracingSeg"),
                )

        comptime if ext_needs_otel_seg(Extensions):
            if self.otel_bytes <= 0:
                raise MerBudgetError.invalid_layout(
                    StaticString("otel_bytes must be > 0"),
                    StaticString("MerOtelSeg"),
                )
            _validate_seg_alignment(
                self.otel_alignment,
                self.root_alignment,
                StaticString("MerOtelSeg"),
            )
        else:
            if self.otel_bytes != 0 or self.otel_alignment != 0:
                raise MerBudgetError.invalid_layout(
                    StaticString(
                        "disabled MerOtelSeg must have zero bytes and alignment"
                    ),
                    StaticString("MerOtelSeg"),
                )

        comptime if ext_needs_sql_seg(Extensions):
            if self.sql_bytes <= 0:
                raise MerBudgetError.invalid_layout(
                    StaticString("sql_bytes must be > 0"),
                    StaticString("MerSqlSeg"),
                )
            _validate_seg_alignment(
                self.sql_alignment,
                self.root_alignment,
                StaticString("MerSqlSeg"),
            )
        else:
            if self.sql_bytes != 0 or self.sql_alignment != 0:
                raise MerBudgetError.invalid_layout(
                    StaticString(
                        "disabled MerSqlSeg must have zero bytes and alignment"
                    ),
                    StaticString("MerSqlSeg"),
                )

        comptime if ext_needs_identity_seg(Extensions):
            if self.identity_bytes <= 0:
                raise MerBudgetError.invalid_layout(
                    StaticString("identity_bytes must be > 0"),
                    StaticString("MerIdentitySeg"),
                )
            _validate_seg_alignment(
                self.identity_alignment,
                self.root_alignment,
                StaticString("MerIdentitySeg"),
            )
        else:
            if self.identity_bytes != 0 or self.identity_alignment != 0:
                raise MerBudgetError.invalid_layout(
                    StaticString(
                        "disabled MerIdentitySeg must have zero bytes and"
                        " alignment"
                    ),
                    StaticString("MerIdentitySeg"),
                )

        comptime if ext_needs_web_seg(Extensions):
            if self.web_bytes <= 0:
                raise MerBudgetError.invalid_layout(
                    StaticString("web_bytes must be > 0"),
                    StaticString("MerWebSeg"),
                )
            _validate_seg_alignment(
                self.web_alignment,
                self.root_alignment,
                StaticString("MerWebSeg"),
            )
        else:
            if self.web_bytes != 0 or self.web_alignment != 0:
                raise MerBudgetError.invalid_layout(
                    StaticString(
                        "disabled MerWebSeg must have zero bytes and alignment"
                    ),
                    StaticString("MerWebSeg"),
                )

        comptime if ext_needs_cache_seg(Extensions):
            _validate_seg_alignment(
                self.cache_alignment,
                self.root_alignment,
                StaticString("MerCacheSeg"),
            )
        else:
            if self.cache_alignment != 0:
                raise MerBudgetError.invalid_layout(
                    StaticString(
                        "disabled MerCacheSeg must have zero alignment"
                    ),
                    StaticString("MerCacheSeg"),
                )

        if self.process_alloc_bytes < 0 or self.process_alloc_ctrl_bytes < 0:
            raise MerBudgetError.invalid_layout(
                StaticString(
                    "process_alloc_bytes and process_alloc_ctrl_bytes must be"
                    " non-negative"
                ),
                StaticString("MerProcessAllocSeg"),
            )
        if (self.process_alloc_ctrl_bytes > 0) != (
            self.process_alloc_bytes > 0
        ):
            raise MerBudgetError.invalid_layout(
                StaticString(
                    "process_alloc_ctrl_bytes must be > 0 iff"
                    " process_alloc_bytes > 0"
                ),
                StaticString("MerProcessAllocCtrlSeg"),
            )
        if self.process_alloc_bytes > 0:
            _validate_seg_alignment(
                self.process_alloc_alignment,
                self.root_alignment,
                StaticString("MerProcessAllocSeg"),
            )
            _validate_seg_alignment(
                self.process_alloc_ctrl_alignment,
                self.root_alignment,
                StaticString("MerProcessAllocCtrlSeg"),
            )
        elif (
            self.process_alloc_alignment != 0
            or self.process_alloc_ctrl_alignment != 0
        ):
            raise MerBudgetError.invalid_layout(
                StaticString(
                    "unused MerProcessAlloc* segments must have zero alignments"
                ),
                StaticString("MerProcessAllocSeg"),
            )

        var required = required_root_bytes[Extensions](self)
        if self.total_root_bytes < required:
            raise MerBudgetError.total_budget_exceeded(
                self.total_root_bytes, required
            )


def _validate_seg_alignment(
    alignment: Int,
    root_alignment: Int,
    seg_name: StaticString,
) raises MerBudgetError:
    if not _is_pow2(alignment):
        raise MerBudgetError.invalid_layout(
            StaticString("segment alignment must be a power of two"), seg_name
        )
    if alignment > root_alignment:
        raise MerBudgetError.invalid_layout(
            StaticString("segment alignment cannot exceed root_alignment"),
            seg_name,
        )
    try:
        _ = PreparedMemory.storage_bytes(0, 0, alignment)
    except err:
        raise MerBudgetError.from_memory(err, seg_name)


def _advance_partition_cursor(
    cursor: Int,
    capacity: Int,
    slot_bytes: Int,
    alignment: Int,
    seg_name: StaticString,
) raises MerBudgetError -> Int:
    var charge: Int
    try:
        charge = PreparedMemory.storage_bytes(capacity, slot_bytes, alignment)
    except err:
        raise MerBudgetError.from_memory(err, seg_name)
    if cursor < 0 or alignment <= 0 or cursor > Int.max - (alignment - 1):
        raise MerBudgetError.from_memory(
            MemoryError(MemoryError.ArithmeticOverflow), seg_name
        )
    var start = align_up(cursor, alignment)
    if start > Int.max - charge:
        raise MerBudgetError.from_memory(
            MemoryError(MemoryError.ArithmeticOverflow), seg_name
        )
    return start + charge


def required_root_bytes[
    Extensions: UInt32
](plan: MerSegmentPlan) raises MerBudgetError -> Int:
    """Compute exact minimum root `MemoryPlan` bytes needed to carve every active partition.
    """
    validate_extension_dependencies[Extensions]()
    var cursor: Int
    try:
        cursor = PreparedMemory.storage_bytes(0, 0, plan.root_alignment)
    except err:
        raise MerBudgetError.from_memory(err, StaticString("root"))

    cursor = _advance_partition_cursor(
        cursor,
        1,
        plan.asgi_rust_bytes,
        plan.asgi_rust_alignment,
        StaticString("MerAsgiRustSeg"),
    )
    cursor = _advance_partition_cursor(
        cursor,
        plan.slots.driver_slots,
        plan.slots.driver_slot_bytes,
        plan.driver_alignment,
        StaticString("MerAsgiDriverSeg"),
    )
    cursor = _advance_partition_cursor(
        cursor,
        plan.slots.payload_slots,
        plan.slots.payload_slot_bytes,
        plan.payload_alignment,
        StaticString("MerAsgiPayloadSeg"),
    )
    cursor = _advance_partition_cursor(
        cursor,
        plan.slots.cleanup_slots,
        plan.slots.cleanup_slot_bytes,
        plan.cleanup_alignment,
        StaticString("MerAsgiCleanupSeg"),
    )
    cursor = _advance_partition_cursor(
        cursor,
        plan.slots.control_slots,
        plan.slots.control_slot_bytes,
        plan.control_alignment,
        StaticString("MerControlSeg"),
    )

    comptime if ext_needs_tracing_seg(Extensions):
        cursor = _advance_partition_cursor(
            cursor,
            1,
            plan.tracing_bytes,
            plan.tracing_alignment,
            StaticString("MerTracingSeg"),
        )
    comptime if ext_needs_otel_seg(Extensions):
        cursor = _advance_partition_cursor(
            cursor,
            1,
            plan.otel_bytes,
            plan.otel_alignment,
            StaticString("MerOtelSeg"),
        )
    comptime if ext_needs_sql_seg(Extensions):
        cursor = _advance_partition_cursor(
            cursor,
            1,
            plan.sql_bytes,
            plan.sql_alignment,
            StaticString("MerSqlSeg"),
        )
    comptime if ext_needs_identity_seg(Extensions):
        cursor = _advance_partition_cursor(
            cursor,
            1,
            plan.identity_bytes,
            plan.identity_alignment,
            StaticString("MerIdentitySeg"),
        )
    comptime if ext_needs_web_seg(Extensions):
        cursor = _advance_partition_cursor(
            cursor,
            1,
            plan.web_bytes,
            plan.web_alignment,
            StaticString("MerWebSeg"),
        )
    comptime if ext_needs_cache_seg(Extensions):
        cursor = _advance_partition_cursor(
            cursor,
            plan.slots.cache_slots,
            plan.slots.cache_slot_bytes,
            plan.cache_alignment,
            StaticString("MerCacheSeg"),
        )

    if plan.process_alloc_bytes > 0:
        cursor = _advance_partition_cursor(
            cursor,
            1,
            plan.process_alloc_bytes,
            plan.process_alloc_alignment,
            StaticString("MerProcessAllocSeg"),
        )
        cursor = _advance_partition_cursor(
            cursor,
            1,
            plan.process_alloc_ctrl_bytes,
            plan.process_alloc_ctrl_alignment,
            StaticString("MerProcessAllocCtrlSeg"),
        )

    return cursor


# ---------------------------------------------------------------------------
# 6. Carved Segments Container (`MerSegments[Extensions]`) & Carving
# ---------------------------------------------------------------------------


struct MerSegments[Extensions: UInt32](Movable):
    """Physically disjoint carved `PreparedMemory` regions (0 bytes for disabled extensions).
    """

    comptime TracingMem: Movable & Deinitable = (
        PreparedMemory if ext_needs_tracing_seg(Self.Extensions) else NoneType
    )
    comptime OtelMem: Movable & Deinitable = (
        PreparedMemory if ext_needs_otel_seg(Self.Extensions) else NoneType
    )
    comptime SqlMem: Movable & Deinitable = (
        PreparedMemory if ext_needs_sql_seg(Self.Extensions) else NoneType
    )
    comptime IdentityMem: Movable & Deinitable = (
        PreparedMemory if ext_needs_identity_seg(Self.Extensions) else NoneType
    )
    comptime WebMem: Movable & Deinitable = (
        PreparedMemory if ext_needs_web_seg(Self.Extensions) else NoneType
    )
    comptime CacheMem: Movable & Deinitable = (
        PreparedMemory if ext_needs_cache_seg(Self.Extensions) else NoneType
    )

    # Core 5 unconditional segments
    var asgi_rust_mem: PreparedMemory
    var asgi_driver_mem: PreparedMemory
    var asgi_payload_mem: PreparedMemory
    var asgi_cleanup_mem: PreparedMemory
    var control_mem: PreparedMemory

    # Optional 6 extension segments (NoneType == 0 bytes when disabled)
    var tracing_mem: Self.TracingMem
    var otel_mem: Self.OtelMem
    var sql_mem: Self.SqlMem
    var identity_mem: Self.IdentityMem
    var web_mem: Self.WebMem
    var cache_mem: Self.CacheMem

    # Optional executable-root ProgramAllocator segments
    var process_alloc_mem: Optional[PreparedMemory]
    var process_alloc_ctrl_mem: Optional[PreparedMemory]

    def __init__(
        out self,
        var asgi_rust_mem: PreparedMemory,
        var asgi_driver_mem: PreparedMemory,
        var asgi_payload_mem: PreparedMemory,
        var asgi_cleanup_mem: PreparedMemory,
        var control_mem: PreparedMemory,
        var tracing_mem: Self.TracingMem,
        var otel_mem: Self.OtelMem,
        var sql_mem: Self.SqlMem,
        var identity_mem: Self.IdentityMem,
        var web_mem: Self.WebMem,
        var cache_mem: Self.CacheMem,
        var process_alloc_mem: Optional[PreparedMemory] = None,
        var process_alloc_ctrl_mem: Optional[PreparedMemory] = None,
    ):
        validate_extension_dependencies[Self.Extensions]()
        self.asgi_rust_mem = asgi_rust_mem^
        self.asgi_driver_mem = asgi_driver_mem^
        self.asgi_payload_mem = asgi_payload_mem^
        self.asgi_cleanup_mem = asgi_cleanup_mem^
        self.control_mem = control_mem^
        self.tracing_mem = tracing_mem^
        self.otel_mem = otel_mem^
        self.sql_mem = sql_mem^
        self.identity_mem = identity_mem^
        self.web_mem = web_mem^
        self.cache_mem = cache_mem^
        self.process_alloc_mem = process_alloc_mem^
        self.process_alloc_ctrl_mem = process_alloc_ctrl_mem^

    def tracing_memory(
        ref self,
    ) -> ref[self] PreparedMemory where (
        Self.Extensions & MER_EXT_TRACING
    ) != 0:
        return _rebind_budget_ref[PreparedMemory, origin_of(self)](
            self.tracing_mem
        )

    def otel_memory(
        ref self,
    ) -> ref[self] PreparedMemory where (Self.Extensions & MER_EXT_OTEL) != 0:
        return _rebind_budget_ref[PreparedMemory, origin_of(self)](
            self.otel_mem
        )

    def sql_memory(
        ref self,
    ) -> ref[self] PreparedMemory where (Self.Extensions & MER_EXT_SQL) != 0:
        return _rebind_budget_ref[PreparedMemory, origin_of(self)](self.sql_mem)

    def identity_memory(
        ref self,
    ) -> ref[self] PreparedMemory where (
        Self.Extensions & MER_EXT_IDENTITY
    ) != 0:
        return _rebind_budget_ref[PreparedMemory, origin_of(self)](
            self.identity_mem
        )

    def web_memory(
        ref self,
    ) -> ref[self] PreparedMemory where (
        Self.Extensions & MER_WEB_SEG_MASK
    ) != 0:
        return _rebind_budget_ref[PreparedMemory, origin_of(self)](self.web_mem)

    def cache_memory(
        ref self,
    ) -> ref[self] PreparedMemory where (
        Self.Extensions & MER_CACHE_SEG_MASK
    ) != 0:
        return _rebind_budget_ref[PreparedMemory, origin_of(self)](
            self.cache_mem
        )


def _carve_partition[
    Tag: AnyType
](
    mem_plan: MemoryPlan,
    capacity: Int,
    slot_bytes: Int,
    alignment: Int,
    seg_name: StaticString,
) raises MerBudgetError -> PreparedMemory:
    try:
        var reg = mem_plan.partition(
            Partition[Tag](capacity, slot_bytes, alignment=alignment)
        )
        return reg.select(RegionKey[Tag]()).try_clone()
    except err:
        raise MerBudgetError.from_memory(err, seg_name)


def carve_mer_segments[
    Extensions: UInt32
](plan: MerSegmentPlan) raises MerBudgetError -> Tuple[
    MerSegments[Extensions], SealedPlan
]:
    """Carve ONLY active `Mer*Seg` partitions from ONE consumer-owned root `MemoryPlan`.
    """
    validate_extension_dependencies[Extensions]()
    plan.validate[Extensions]()

    var mem_plan: MemoryPlan
    try:
        mem_plan = MemoryPlan(
            plan.total_root_bytes, alignment=plan.root_alignment
        )
    except err:
        raise MerBudgetError.from_memory(err, StaticString("root"))

    # Core 5 unconditional partitions
    var asgi_rust_mem = _carve_partition[MerAsgiRustSeg](
        mem_plan,
        1,
        plan.asgi_rust_bytes,
        plan.asgi_rust_alignment,
        StaticString("MerAsgiRustSeg"),
    )
    var asgi_driver_mem = _carve_partition[MerAsgiDriverSeg](
        mem_plan,
        plan.slots.driver_slots,
        plan.slots.driver_slot_bytes,
        plan.driver_alignment,
        StaticString("MerAsgiDriverSeg"),
    )
    var asgi_payload_mem = _carve_partition[MerAsgiPayloadSeg](
        mem_plan,
        plan.slots.payload_slots,
        plan.slots.payload_slot_bytes,
        plan.payload_alignment,
        StaticString("MerAsgiPayloadSeg"),
    )
    var asgi_cleanup_mem = _carve_partition[MerAsgiCleanupSeg](
        mem_plan,
        plan.slots.cleanup_slots,
        plan.slots.cleanup_slot_bytes,
        plan.cleanup_alignment,
        StaticString("MerAsgiCleanupSeg"),
    )
    var control_mem = _carve_partition[MerControlSeg](
        mem_plan,
        plan.slots.control_slots,
        plan.slots.control_slot_bytes,
        plan.control_alignment,
        StaticString("MerControlSeg"),
    )

    # Optional 6 extension partitions — carved ONLY when enabled at comptime
    comptime Segs = MerSegments[Extensions]

    var tracing_mem: Segs.TracingMem
    comptime if ext_needs_tracing_seg(Extensions):
        tracing_mem = rebind_var[Segs.TracingMem](
            _carve_partition[MerTracingSeg](
                mem_plan,
                1,
                plan.tracing_bytes,
                plan.tracing_alignment,
                StaticString("MerTracingSeg"),
            )
        )
    else:
        tracing_mem = rebind_var[Segs.TracingMem](NoneType())

    var otel_mem: Segs.OtelMem
    comptime if ext_needs_otel_seg(Extensions):
        otel_mem = rebind_var[Segs.OtelMem](
            _carve_partition[MerOtelSeg](
                mem_plan,
                1,
                plan.otel_bytes,
                plan.otel_alignment,
                StaticString("MerOtelSeg"),
            )
        )
    else:
        otel_mem = rebind_var[Segs.OtelMem](NoneType())

    var sql_mem: Segs.SqlMem
    comptime if ext_needs_sql_seg(Extensions):
        sql_mem = rebind_var[Segs.SqlMem](
            _carve_partition[MerSqlSeg](
                mem_plan,
                1,
                plan.sql_bytes,
                plan.sql_alignment,
                StaticString("MerSqlSeg"),
            )
        )
    else:
        sql_mem = rebind_var[Segs.SqlMem](NoneType())

    var identity_mem: Segs.IdentityMem
    comptime if ext_needs_identity_seg(Extensions):
        identity_mem = rebind_var[Segs.IdentityMem](
            _carve_partition[MerIdentitySeg](
                mem_plan,
                1,
                plan.identity_bytes,
                plan.identity_alignment,
                StaticString("MerIdentitySeg"),
            )
        )
    else:
        identity_mem = rebind_var[Segs.IdentityMem](NoneType())

    var web_mem: Segs.WebMem
    comptime if ext_needs_web_seg(Extensions):
        web_mem = rebind_var[Segs.WebMem](
            _carve_partition[MerWebSeg](
                mem_plan,
                1,
                plan.web_bytes,
                plan.web_alignment,
                StaticString("MerWebSeg"),
            )
        )
    else:
        web_mem = rebind_var[Segs.WebMem](NoneType())

    var cache_mem: Segs.CacheMem
    comptime if ext_needs_cache_seg(Extensions):
        cache_mem = rebind_var[Segs.CacheMem](
            _carve_partition[MerCacheSeg](
                mem_plan,
                plan.slots.cache_slots,
                plan.slots.cache_slot_bytes,
                plan.cache_alignment,
                StaticString("MerCacheSeg"),
            )
        )
    else:
        cache_mem = rebind_var[Segs.CacheMem](NoneType())

    # Optional executable-root ProgramAllocator partitions
    var process_alloc_mem: Optional[PreparedMemory] = None
    var process_alloc_ctrl_mem: Optional[PreparedMemory] = None
    if plan.process_alloc_bytes > 0:
        process_alloc_mem = _carve_partition[MerProcessAllocSeg](
            mem_plan,
            1,
            plan.process_alloc_bytes,
            plan.process_alloc_alignment,
            StaticString("MerProcessAllocSeg"),
        )
        process_alloc_ctrl_mem = _carve_partition[MerProcessAllocCtrlSeg](
            mem_plan,
            1,
            plan.process_alloc_ctrl_bytes,
            plan.process_alloc_ctrl_alignment,
            StaticString("MerProcessAllocCtrlSeg"),
        )

    var sealed = mem_plan^.seal()
    var segs = Segs(
        asgi_rust_mem^,
        asgi_driver_mem^,
        asgi_payload_mem^,
        asgi_cleanup_mem^,
        control_mem^,
        tracing_mem^,
        otel_mem^,
        sql_mem^,
        identity_mem^,
        web_mem^,
        cache_mem^,
        process_alloc_mem^,
        process_alloc_ctrl_mem^,
    )
    return (segs^, sealed^)


# ---------------------------------------------------------------------------
# 7. Runtime Demand-Floor Validation & Zero-Leak Teardown Check
# ---------------------------------------------------------------------------


def validate_segment_floor(
    cap_bytes: Int,
    required_bytes: Int,
    seg_name: StaticString,
) raises MerBudgetError:
    """Assert `cap_bytes >= required_bytes` strictly without clamping."""
    if cap_bytes < 0 or required_bytes < 0:
        raise MerBudgetError.invalid_layout(
            StaticString(
                "segment cap and required demand must be non-negative"
            ),
            seg_name,
        )
    if cap_bytes < required_bytes:
        raise MerBudgetError.segment_under_demand(
            seg_name, cap_bytes, required_bytes
        )


def validate_alignment_floor(
    configured_alignment: Int,
    required_alignment: Int,
    root_alignment: Int,
    seg_name: StaticString,
) raises MerBudgetError:
    """Assert `configured_alignment` is a power of two in `[required_alignment, root_alignment]`.
    """
    if not _is_pow2(configured_alignment) or not _is_pow2(required_alignment):
        raise MerBudgetError.invalid_layout(
            StaticString("alignment must be a power of two"), seg_name
        )
    if configured_alignment < required_alignment:
        raise MerBudgetError.invalid_layout(
            StaticString("segment alignment is below queried bridge floor"),
            seg_name,
        )
    if configured_alignment > root_alignment:
        raise MerBudgetError.invalid_layout(
            StaticString("segment alignment exceeds root_alignment"), seg_name
        )


def validate_asgi_rust_demand(
    plan: MerSegmentPlan,
    tokio_cfg: AsgiTokioConfig,
    capacities: AsgiHostCapacities,
) raises MerBudgetError -> AsgiRustDemand:
    """Query untouched `asgi` Rust demand and validate `MerAsgiRustSeg` byte & alignment floors.
    """
    var demand: AsgiRustDemand
    try:
        demand = query_rust_demand(tokio_cfg, capacities)
    except:
        raise MerBudgetError.demand_query_failed(
            StaticString("MerAsgiRustSeg"),
            StaticString("query_rust_demand failed"),
        )
    validate_segment_floor(
        plan.asgi_rust_bytes,
        demand.min_total_bytes,
        StaticString("MerAsgiRustSeg"),
    )
    validate_alignment_floor(
        plan.asgi_rust_alignment,
        demand.required_alignment,
        plan.root_alignment,
        StaticString("MerAsgiRustSeg"),
    )
    return demand


def validate_tracing_demand(
    plan: MerSegmentPlan,
    capacity: TracingCapacity,
) raises MerBudgetError -> TracingDemand:
    """Query untouched `effect_tracing` demand and validate `MerTracingSeg` floors.
    """
    var demand: TracingDemand
    try:
        demand = query_tracing_demand(capacity)
    except:
        raise MerBudgetError.demand_query_failed(
            StaticString("MerTracingSeg"),
            StaticString("query_tracing_demand failed"),
        )
    validate_segment_floor(
        plan.tracing_bytes,
        demand.min_total_bytes,
        StaticString("MerTracingSeg"),
    )
    validate_alignment_floor(
        plan.tracing_alignment,
        demand.required_alignment,
        plan.root_alignment,
        StaticString("MerTracingSeg"),
    )
    return demand


def validate_otel_demand(
    plan: MerSegmentPlan,
    capacity: OtelCapacity,
) raises MerBudgetError -> OtelDemand:
    """Query untouched `effect_otel` demand and validate `MerOtelSeg` floors."""
    var demand: OtelDemand
    try:
        demand = query_otel_demand(capacity)
    except:
        raise MerBudgetError.demand_query_failed(
            StaticString("MerOtelSeg"),
            StaticString("query_otel_demand failed"),
        )
    validate_segment_floor(
        plan.otel_bytes,
        demand.min_total_bytes,
        StaticString("MerOtelSeg"),
    )
    validate_alignment_floor(
        plan.otel_alignment,
        demand.required_alignment,
        plan.root_alignment,
        StaticString("MerOtelSeg"),
    )
    return demand


def validate_sql_demand(
    plan: MerSegmentPlan,
    capacities: SqlCapacities,
) raises MerBudgetError -> SqlDemand:
    """Query untouched `effect_sql` demand and validate `MerSqlSeg` floors."""
    var demand: SqlDemand
    try:
        demand = query_sql_demand(capacities)
    except:
        raise MerBudgetError.demand_query_failed(
            StaticString("MerSqlSeg"),
            StaticString("query_sql_demand failed"),
        )
    validate_segment_floor(
        plan.sql_bytes,
        demand.min_total_bytes,
        StaticString("MerSqlSeg"),
    )
    validate_alignment_floor(
        plan.sql_alignment,
        demand.required_alignment,
        plan.root_alignment,
        StaticString("MerSqlSeg"),
    )
    return demand


def validate_identity_demand(
    plan: MerSegmentPlan,
    capacities: IdentityCapacity,
) raises MerBudgetError -> IdentityDemand:
    """Query untouched `effect_server_identity` demand and validate `MerIdentitySeg` floors.
    """
    var demand: IdentityDemand
    try:
        demand = query_identity_demand(capacities)
    except:
        raise MerBudgetError.demand_query_failed(
            StaticString("MerIdentitySeg"),
            StaticString("query_identity_demand failed"),
        )
    validate_segment_floor(
        plan.identity_bytes,
        demand.min_total_segment_bytes,
        StaticString("MerIdentitySeg"),
    )
    validate_alignment_floor(
        plan.identity_alignment,
        demand.required_alignment,
        plan.root_alignment,
        StaticString("MerIdentitySeg"),
    )
    return demand


def validate_web_demand(
    plan: MerSegmentPlan,
    capacities: WebCapacities,
) raises MerBudgetError -> WebDemand:
    """Query untouched `effect_server_web` demand and validate `MerWebSeg` floors.
    """
    var demand: WebDemand
    try:
        demand = query_web_demand(capacities)
    except:
        raise MerBudgetError.demand_query_failed(
            StaticString("MerWebSeg"),
            StaticString("query_web_demand failed"),
        )
    validate_segment_floor(
        plan.web_bytes,
        demand.min_total_segment_bytes,
        StaticString("MerWebSeg"),
    )
    validate_alignment_floor(
        plan.web_alignment,
        demand.required_alignment,
        plan.root_alignment,
        StaticString("MerWebSeg"),
    )
    return demand


@fieldwise_init
struct MerSegmentLeakEntry(
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    """Per-segment zero-leak telemetry snapshot captured during `MerServer` teardown.
    """

    var name: StaticString
    var active_slots: Int
    var active_bytes: Int
    var refusals: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass


def _segment_leak_entry(
    name: StaticString, mem: PreparedMemory
) -> MerSegmentLeakEntry:
    var u = mem.usage()
    return MerSegmentLeakEntry(
        name=name,
        active_slots=u.active,
        active_bytes=_segment_leaked_bytes(mem),
        refusals=u.refusals,
    )


def collect_mer_segment_leaks[
    Extensions: UInt32
](segs: MerSegments[Extensions]) -> List[MerSegmentLeakEntry]:
    """Collect per-segment zero-leak telemetry across all carved application segments.
    """
    var entries = List[MerSegmentLeakEntry]()
    entries.append(
        _segment_leak_entry(StaticString("asgi_rust"), segs.asgi_rust_mem)
    )
    entries.append(
        _segment_leak_entry(StaticString("asgi_driver"), segs.asgi_driver_mem)
    )
    entries.append(
        _segment_leak_entry(StaticString("asgi_payload"), segs.asgi_payload_mem)
    )
    entries.append(
        _segment_leak_entry(StaticString("asgi_cleanup"), segs.asgi_cleanup_mem)
    )
    entries.append(
        _segment_leak_entry(StaticString("control"), segs.control_mem)
    )
    comptime if ext_needs_tracing_seg(Extensions):
        entries.append(
            _segment_leak_entry(
                StaticString("tracing"),
                _rebind_budget_ref[PreparedMemory, origin_of(segs)](
                    segs.tracing_mem
                ),
            )
        )
    comptime if ext_needs_otel_seg(Extensions):
        entries.append(
            _segment_leak_entry(
                StaticString("otel"),
                _rebind_budget_ref[PreparedMemory, origin_of(segs)](
                    segs.otel_mem
                ),
            )
        )
    comptime if ext_needs_sql_seg(Extensions):
        entries.append(
            _segment_leak_entry(
                StaticString("sql"),
                _rebind_budget_ref[PreparedMemory, origin_of(segs)](
                    segs.sql_mem
                ),
            )
        )
    comptime if ext_needs_identity_seg(Extensions):
        entries.append(
            _segment_leak_entry(
                StaticString("identity"),
                _rebind_budget_ref[PreparedMemory, origin_of(segs)](
                    segs.identity_mem
                ),
            )
        )
    comptime if ext_needs_web_seg(Extensions):
        entries.append(
            _segment_leak_entry(
                StaticString("web"),
                _rebind_budget_ref[PreparedMemory, origin_of(segs)](
                    segs.web_mem
                ),
            )
        )
    comptime if ext_needs_cache_seg(Extensions):
        entries.append(
            _segment_leak_entry(
                StaticString("cache"),
                _rebind_budget_ref[PreparedMemory, origin_of(segs)](
                    segs.cache_mem
                ),
            )
        )
    return entries^


def _segment_leaked_bytes(mem: PreparedMemory) -> Int:
    var u = mem.usage()
    if u.active == 0 and u.active_payload == 0:
        return 0
    if u.active_payload > 0:
        return u.active_payload
    return u.active_backing


def check_mer_zero_leaks[
    Extensions: UInt32
](segs: MerSegments[Extensions]) -> Int:
    """Return total leaked active bytes across all carved application segments (0 = zero leaks).

    Inspects all 5 core segments plus every active optional segment enabled by `Extensions`.
    Executable-root `process_alloc_mem` / `process_alloc_ctrl_mem` are excluded because the
    process-lifetime global allocator pin intentionally remains charged until OS process exit.
    """
    var total = 0
    total += _segment_leaked_bytes(segs.asgi_rust_mem)
    total += _segment_leaked_bytes(segs.asgi_driver_mem)
    total += _segment_leaked_bytes(segs.asgi_payload_mem)
    total += _segment_leaked_bytes(segs.asgi_cleanup_mem)
    total += _segment_leaked_bytes(segs.control_mem)

    comptime if ext_needs_tracing_seg(Extensions):
        total += _segment_leaked_bytes(
            _rebind_budget_ref[PreparedMemory, origin_of(segs)](
                segs.tracing_mem
            )
        )
    comptime if ext_needs_otel_seg(Extensions):
        total += _segment_leaked_bytes(
            _rebind_budget_ref[PreparedMemory, origin_of(segs)](segs.otel_mem)
        )
    comptime if ext_needs_sql_seg(Extensions):
        total += _segment_leaked_bytes(
            _rebind_budget_ref[PreparedMemory, origin_of(segs)](segs.sql_mem)
        )
    comptime if ext_needs_identity_seg(Extensions):
        total += _segment_leaked_bytes(
            _rebind_budget_ref[PreparedMemory, origin_of(segs)](
                segs.identity_mem
            )
        )
    comptime if ext_needs_web_seg(Extensions):
        total += _segment_leaked_bytes(
            _rebind_budget_ref[PreparedMemory, origin_of(segs)](segs.web_mem)
        )
    comptime if ext_needs_cache_seg(Extensions):
        total += _segment_leaked_bytes(
            _rebind_budget_ref[PreparedMemory, origin_of(segs)](segs.cache_mem)
        )

    return total
