"""Zero-socket dummy request builder, minimal `DummyTestEnv`, and self-contained regional test
arena (`MerDummyMemory`) for `@mpkgs/mer` (`mer.testing.dummy_request`).

Enforces strict zero magic numbers, zero silent clamps, and zero out-of-`R` allocations:
- `MerDummyMemory` computes the exact root `MemoryPlan` byte budget mathematically from
  consumer-supplied `(control_slots, control_slot_bytes, payload_slots, payload_slot_bytes,
  alignment)` via `PreparedMemory.storage_bytes` + `Partition.storage_bytes` and reports exact
  leaked active bytes via `assert_zero_leaks()`.
- `DummyTestEnv` is the minimal `HasMemory` environment for pure-Mojo `Effect` tests, with
  optional `effect.AtomicRef[List[String]]` callback tracing inside consumer `PreparedMemory`.
- `DummyRequest` and `make_dummy_request` wrap `MerRequest.dummy(...)` with fluent helpers
  (`with_header`, `with_body_text`, `with_matchdict`, `with_locale`, `with_nonce`,
  `with_principal`, etc.) and zero-FFI pure-Mojo matchdict inspection (`dummy_matchdict`).
"""

from std.math import align_up
from effect import (
    AtomicRef,
    CACHE_LINE_ALIGNMENT,
    HasMemory,
    MemoryError,
    MemoryPlan,
    Partition,
    PreparedMemory,
    RegionAllocator,
    RegionKey,
    SealedPlan,
)
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from effect_otel import OtelRequestContext
from effect_server_identity import ScopeIdentityGrant
from effect_server_web import ForwardedInfo
from ..http import MerRequest


# ---------------------------------------------------------------------------
# Internal Segment Tags & Checked Layout Arithmetic
# ---------------------------------------------------------------------------


struct _MerDummyControlSeg:
    """Regional test partition backing `Effect` graph nodes, drivers, and control slots.
    """

    pass


struct _MerDummyPayloadSeg:
    """Regional test partition backing `RegionAllocator` request/response payload bytes.
    """

    pass


@inline(.always)
def _is_pow2(n: Int) -> Bool:
    return n > 0 and (n & (n - 1)) == 0


def _checked_add(a: Int, b: Int) raises MemoryError -> Int:
    if a < 0 or b < 0 or a > Int.max - b:
        raise MemoryError(MemoryError.ArithmeticOverflow)
    return a + b


def _checked_align_up(n: Int, alignment: Int) raises MemoryError -> Int:
    if not _is_pow2(alignment) or n < 0:
        raise MemoryError(MemoryError.InvalidLayout)
    _ = _checked_add(n, alignment - 1)
    return align_up(n, alignment)


def _active_leaked_bytes(mem: PreparedMemory) -> Int:
    var u = mem.usage()
    if u.active == 0 and u.active_payload == 0:
        return 0
    if u.active_payload > 0:
        return u.active_payload
    return u.active_backing


# ---------------------------------------------------------------------------
# 1. Minimal Pure Test Environment (`DummyTestEnv`)
# ---------------------------------------------------------------------------


struct DummyTestEnv(HasMemory, Movable, UnsafeAuditedCapture):
    """Minimal pure-Mojo `R` environment for zero-socket `Effect[MerResponse, MerError[E], R]` tests.

    Carries the consumer's `PreparedMemory` control slab plus an optional `effect.AtomicRef`
    trace log (0 active slots when omitted) so pure `thin` response and finished callbacks can
    record ordered observations without ambient globals.
    """

    var _mem: PreparedMemory
    var _trace: Optional[AtomicRef[List[String]]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        # SAFETY: `_mem` retains its prepared slab and optional `_trace` retains
        # an `AtomicRef` cell of owned `List[String]` entries in that same slab.
        require_owned_capture[PreparedMemory]()

    def __init__(
        out self,
        var mem: PreparedMemory,
        var trace: Optional[AtomicRef[List[String]]] = None,
    ):
        self._mem = mem^
        self._trace = trace^

    def memory(ref self) -> ref[self] PreparedMemory:
        return self._mem

    def try_clone(self) raises MemoryError -> Self:
        var trace_clone: Optional[AtomicRef[List[String]]] = None
        if case .some(ref slot) = self._trace:
            trace_clone = slot.try_clone()
        return Self(self._mem.try_clone(), trace_clone^)

    def has_trace(self) -> Bool:
        return Bool(self._trace)

    def record_trace(self, entry: String):
        """Append `entry` to the optional regional trace log if attached."""
        if case .some(ref trace) = self._trace:

            def _append(mut entries: List[String]) {imm entry} -> Int:
                entries.append(entry.copy())
                return len(entries)

            _ = trace.modify_in_place_now[Int](_append)

    def record_trace_static(self, entry: StaticString):
        """Append static `entry` to the optional regional trace log if attached.
        """
        self.record_trace(String(entry))

    def trace_entries(self) -> List[String]:
        """Return an owned snapshot of all recorded trace entries (empty when untraced).
        """
        if case .some(ref trace) = self._trace:
            return read_trace_entries(trace)
        return List[String]()


def read_trace_entries(trace: AtomicRef[List[String]]) -> List[String]:
    """Read an owned snapshot of all entries stored in a regional `AtomicRef[List[String]]`.
    """

    def _snapshot(entries: List[String]) -> List[String]:
        return entries.copy()

    return trace.with_now[List[String]](_snapshot)


# ---------------------------------------------------------------------------
# 2. Self-Contained Regional Test Arena (`MerDummyMemory`)
# ---------------------------------------------------------------------------


struct MerDummyMemory(Movable, UnsafeAuditedCapture):
    """Self-contained two-partition regional test arena (`MemoryPlan` + `PreparedMemory` +
    `RegionAllocator` + `SealedPlan`) with exact consumer-supplied geometry and 0-leak checking.

    Enforces zero magic numbers and zero silent clamps: every slot count and slot byte width
    must be explicitly supplied by the test caller and strictly positive.
    """

    var _sealed: SealedPlan
    var _control: PreparedMemory
    var _payload: PreparedMemory
    var _payload_alloc: RegionAllocator

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[PreparedMemory]()
        require_owned_capture[RegionAllocator]()

    @staticmethod
    def required_root_bytes(
        control_slots: Int,
        control_slot_bytes: Int,
        payload_slots: Int,
        payload_slot_bytes: Int,
        alignment: Int = CACHE_LINE_ALIGNMENT,
    ) raises MemoryError -> Int:
        """Compute exact root `MemoryPlan` byte size for the two disjoint test partitions.
        """
        if (
            control_slots <= 0
            or control_slot_bytes <= 0
            or payload_slots <= 0
            or payload_slot_bytes <= 0
            or not _is_pow2(alignment)
        ):
            raise MemoryError(MemoryError.InvalidLayout)

        var cursor = PreparedMemory.storage_bytes(0, 0, alignment)
        var ctrl_part = Partition[_MerDummyControlSeg](
            control_slots, control_slot_bytes, alignment=alignment
        )
        var pay_part = Partition[_MerDummyPayloadSeg](
            payload_slots, payload_slot_bytes, alignment=alignment
        )

        cursor = _checked_align_up(cursor, alignment)
        cursor = _checked_add(cursor, ctrl_part.storage_bytes())
        cursor = _checked_align_up(cursor, alignment)
        cursor = _checked_add(cursor, pay_part.storage_bytes())
        return cursor

    def __init__(
        out self,
        control_slots: Int,
        control_slot_bytes: Int,
        payload_slots: Int,
        payload_slot_bytes: Int,
        alignment: Int = CACHE_LINE_ALIGNMENT,
    ) raises MemoryError:
        """Carve exact-sized control and payload partitions from ONE sealed `MemoryPlan`.
        """
        var total_bytes = Self.required_root_bytes(
            control_slots,
            control_slot_bytes,
            payload_slots,
            payload_slot_bytes,
            alignment=alignment,
        )
        var plan = MemoryPlan(total_bytes, alignment=alignment)
        var ctrl_reg = plan.partition(
            Partition[_MerDummyControlSeg](
                control_slots, control_slot_bytes, alignment=alignment
            )
        )
        var pay_reg = plan.partition(
            Partition[_MerDummyPayloadSeg](
                payload_slots, payload_slot_bytes, alignment=alignment
            )
        )
        var sealed = plan^.seal()
        var ctrl_mem = ctrl_reg.select(
            RegionKey[_MerDummyControlSeg]()
        ).try_clone()
        var pay_mem = pay_reg.select(
            RegionKey[_MerDummyPayloadSeg]()
        ).try_clone()
        var pay_alloc = RegionAllocator(pay_mem)

        self._sealed = sealed^
        self._control = ctrl_mem^
        self._payload = pay_mem^
        self._payload_alloc = pay_alloc^

    def __init__(
        out self,
        *,
        var sealed: SealedPlan,
        var control: PreparedMemory,
        var payload: PreparedMemory,
        var payload_alloc: RegionAllocator,
    ):
        self._sealed = sealed^
        self._control = control^
        self._payload = payload^
        self._payload_alloc = payload_alloc^

    def __deinit__(deinit self):
        _ = self._payload_alloc^
        _ = self._payload^
        _ = self._control^
        _ = self._sealed^

    @staticmethod
    def with_root_bytes(
        total_root_bytes: Int,
        control_slots: Int,
        control_slot_bytes: Int,
        payload_slots: Int,
        payload_slot_bytes: Int,
        alignment: Int = CACHE_LINE_ALIGNMENT,
    ) raises MemoryError -> Self:
        """Construct a `MerDummyMemory` inside an explicit consumer-supplied `total_root_bytes` budget.
        """
        if (
            total_root_bytes <= 0
            or control_slots <= 0
            or control_slot_bytes <= 0
            or payload_slots <= 0
            or payload_slot_bytes <= 0
            or not _is_pow2(alignment)
        ):
            raise MemoryError(MemoryError.InvalidLayout)

        var plan = MemoryPlan(total_root_bytes, alignment=alignment)
        var ctrl_reg = plan.partition(
            Partition[_MerDummyControlSeg](
                control_slots, control_slot_bytes, alignment=alignment
            )
        )
        var pay_reg = plan.partition(
            Partition[_MerDummyPayloadSeg](
                payload_slots, payload_slot_bytes, alignment=alignment
            )
        )
        var sealed = plan^.seal()
        var ctrl_mem = ctrl_reg.select(
            RegionKey[_MerDummyControlSeg]()
        ).try_clone()
        var pay_mem = pay_reg.select(
            RegionKey[_MerDummyPayloadSeg]()
        ).try_clone()
        var pay_alloc = RegionAllocator(pay_mem)
        return Self(
            sealed=sealed^,
            control=ctrl_mem^,
            payload=pay_mem^,
            payload_alloc=pay_alloc^,
        )

    def control_memory(ref self) -> ref[self] PreparedMemory:
        return self._control

    def payload_memory(ref self) -> ref[self] PreparedMemory:
        return self._payload

    def payload_allocator(ref self) -> ref[self] RegionAllocator:
        return self._payload_alloc

    def clone_control(self) raises MemoryError -> PreparedMemory:
        return self._control.try_clone()

    def clone_payload_allocator(self) raises MemoryError -> RegionAllocator:
        return self._payload_alloc.try_clone()

    def make_env(
        self,
        var trace: Optional[AtomicRef[List[String]]] = None,
    ) raises MemoryError -> DummyTestEnv:
        """Create a fresh `DummyTestEnv` retaining this arena's control memory.
        """
        return DummyTestEnv(self._control.try_clone(), trace^)

    def prepare_trace(self) raises MemoryError -> AtomicRef[List[String]]:
        """Prepare an `effect.AtomicRef[List[String]]` callback trace log in control memory.
        """
        var outcome = AtomicRef[List[String]].prepare(
            self._control, List[String]()
        )
        try:
            return outcome^.take()
        except refusal:
            var reason = refusal.reason.copy()
            _ = refusal^
            raise reason^

    def total_committed_bytes(self) -> Int:
        return self._sealed.committed()

    def control_active_slots(self) -> Int:
        return self._control.usage().active

    def payload_active_slots(self) -> Int:
        return self._payload.usage().active

    def control_leaked_bytes(self) -> Int:
        return _active_leaked_bytes(self._control)

    def payload_leaked_bytes(self) -> Int:
        return _active_leaked_bytes(self._payload)

    def assert_zero_leaks(self) -> Int:
        """Return total active leaked bytes across control and payload partitions (`0` = zero leaks).
        """
        return self.control_leaked_bytes() + self.payload_leaked_bytes()

    def check_zero_leaks(self) -> Int:
        """Alias for `assert_zero_leaks()`, returning active leaked bytes (`0` = zero leaks).
        """
        return self.assert_zero_leaks()


# ---------------------------------------------------------------------------
# 3. Pure-Mojo Matchdict Reader & `make_dummy_request` Factories
# ---------------------------------------------------------------------------


def dummy_matchdict[
    R: HasMemory & Deinitable
](req: MerRequest[R], key: StaticString) -> Optional[String]:
    """Read an explicit/dispatched `matchdict` entry purely in Mojo (zero Rust FFI symbols).
    """
    for i in range(len(req._matchdict)):
        if req._matchdict[i].key_equals(key):
            return req._matchdict[i].value.copy()
    return None


def make_dummy_request[
    R: HasMemory & Deinitable = DummyTestEnv
](
    method: String,
    path: String,
    construction: PreparedMemory,
    payload_alloc: RegionAllocator,
    query_string: String = String(""),
    scheme: String = String("http"),
    host: String = String("localhost"),
) raises MemoryError -> MerRequest[R]:
    """Construct a zero-socket `MerRequest[R]` backed by consumer `construction` & `payload_alloc`.
    """
    return MerRequest[R].dummy(
        method,
        path,
        construction,
        payload_alloc,
        query_string=query_string,
        scheme=scheme,
        host=host,
    )


def make_dummy_request_from_memory(
    memory: MerDummyMemory,
    method: String,
    path: String,
    query_string: String = String(""),
    scheme: String = String("http"),
    host: String = String("localhost"),
) raises MemoryError -> MerRequest[DummyTestEnv]:
    """Construct a zero-socket `MerRequest[DummyTestEnv]` directly from `MerDummyMemory`.
    """
    return make_dummy_request[DummyTestEnv](
        method,
        path,
        memory.control_memory(),
        memory.payload_allocator(),
        query_string=query_string,
        scheme=scheme,
        host=host,
    )


# ---------------------------------------------------------------------------
# 4. Fluent Pyramid `DummyRequest[R]` Builder
# ---------------------------------------------------------------------------


struct DummyRequest[R: HasMemory & Deinitable = DummyTestEnv](
    Movable, UnsafeAuditedCapture
):
    """Ergonomic Pyramid-style fluent builder wrapping a zero-socket `MerRequest[R]`.
    """

    var _req: MerRequest[Self.R]

    @staticmethod
    @inline(.always)
    def audit_capture():
        MerRequest[Self.R].audit_capture()

    def __init__(
        out self,
        method: String,
        path: String,
        construction: PreparedMemory,
        payload_alloc: RegionAllocator,
        query_string: String = String(""),
        scheme: String = String("http"),
        host: String = String("localhost"),
    ) raises MemoryError:
        self._req = make_dummy_request[Self.R](
            method,
            path,
            construction,
            payload_alloc,
            query_string=query_string,
            scheme=scheme,
            host=host,
        )

    def __init__(out self, *, var request: MerRequest[Self.R]):
        self._req = request^

    @staticmethod
    def from_memory(
        memory: MerDummyMemory,
        method: String,
        path: String,
        query_string: String = String(""),
        scheme: String = String("http"),
        host: String = String("localhost"),
    ) raises MemoryError -> Self:
        """Create a fluent `DummyRequest` backed directly by `memory`."""
        return Self(
            method,
            path,
            memory.control_memory(),
            memory.payload_allocator(),
            query_string=query_string,
            scheme=scheme,
            host=host,
        )

    # -----------------------------------------------------------------------
    # Fluent Modifiers (`var self -> Self`)
    # -----------------------------------------------------------------------

    def with_header(var self, name: String, value: String) -> Self:
        """Set (replace case-insensitively) a dummy request header."""
        self._req.set_dummy_header(name, value)
        return self^

    def with_added_header(var self, name: String, value: String) -> Self:
        """Append a dummy request header without replacing earlier occurrences.
        """
        self._req.add_dummy_header(name, value)
        return self^

    def with_body(
        var self, data: Span[mut=False, UInt8, _]
    ) raises MemoryError -> Self:
        """Stage raw request body bytes inside the regional payload allocator.
        """
        self._req.set_dummy_body(data)
        return self^

    def with_body_text(var self, text: String) raises MemoryError -> Self:
        """Stage UTF-8 request body text inside the regional payload allocator.
        """
        self._req.set_dummy_body_text(text)
        return self^

    def with_matchdict(var self, key: String, value: String) -> Self:
        """Set or overwrite an explicit route `matchdict` entry."""
        self._req.set_matchdict_entry(key, value)
        return self^

    def with_matched_route(var self, id: UInt32, name: String) -> Self:
        """Pre-populate `matched_route_id` and `matched_route_name` on the dummy request.
        """
        self._req.set_matched_route(id, name)
        return self^

    def with_locale(var self, locale_name: String) -> Self:
        """Set Pyramid `request.locale_name` on the dummy request."""
        self._req.locale_name = locale_name.copy()
        return self^

    def with_nonce(var self, nonce: String) -> Self:
        """Set per-request CSP nonce (`req.nonce()`) on the dummy request."""
        self._req.set_dummy_nonce(nonce)
        return self^

    def with_principal(var self, principal_id: String) -> Self:
        """Set `request.principal_id` on the dummy request (`None` when empty).
        """
        if principal_id.byte_length() > 0:
            self._req.principal_id = principal_id.copy()
        else:
            self._req.principal_id = None
        return self^

    def without_principal(var self) -> Self:
        """Clear `request.principal_id` back to anonymous (`None`)."""
        self._req.principal_id = None
        return self^

    def with_client_host(var self, client_host: String) -> Self:
        """Set `request.client_host()` on the dummy request."""
        self._req.set_dummy_client_host(client_host)
        return self^

    def with_raw_path(var self, raw_path: String) -> Self:
        """Set `request.raw_path()` on the dummy request."""
        self._req.set_dummy_raw_path(raw_path)
        return self^

    def with_override_renderer(var self, renderer_name: String) -> Self:
        """Set `request.override_renderer` on the dummy request."""
        self._req.set_override_renderer(renderer_name)
        return self^

    def with_forwarded(var self, forwarded: ForwardedInfo) -> Self:
        """Stage Layer-1 `ForwardedInfo` projection on the dummy request."""
        self._req.set_dummy_forwarded(forwarded)
        return self^

    def with_identity_grant(var self, grant: ScopeIdentityGrant) -> Self:
        """Stage Layer-1 `ScopeIdentityGrant` projection on the dummy request.
        """
        self._req.set_dummy_identity_grant(grant)
        return self^

    def with_otel_context(var self, ctx: OtelRequestContext) -> Self:
        """Stage Layer-1 `OtelRequestContext` projection on the dummy request.
        """
        self._req.set_dummy_otel_context(ctx)
        return self^

    # -----------------------------------------------------------------------
    # Materialization & Read Accessors
    # -----------------------------------------------------------------------

    def build(deinit self) -> MerRequest[Self.R]:
        """Unwrap and transfer the configured `MerRequest[R]`."""
        return self._req^

    def into_request(deinit self) -> MerRequest[Self.R]:
        """Alias for `build()` returning the owned `MerRequest[R]`."""
        return self._req^

    def as_request(ref self) -> ref[self] MerRequest[Self.R]:
        """Borrow the inner `MerRequest[R]` (mutability follows `self`)."""
        return self._req

    def matchdict(self, key: StaticString) -> Optional[String]:
        """Look up an explicit matchdict entry purely in Mojo (zero Rust FFI).
        """
        return dummy_matchdict(self._req, key)
