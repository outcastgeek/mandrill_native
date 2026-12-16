"""Finite independent hydration pages retain real row and byte leases."""
from .types import (
    HydrationError,
    PreparedHydrationError,
    HydrationImportOutcome,
)
from .bytes import PreparedHydrationBytes
from ..registry.identity import AtomId
from ...core.outcome import Outcome
from ...memory.storage import (
    CACHE_LINE_ALIGNMENT,
    MemoryPlan,
    MemoryError,
    PreparedMemory,
    Partition,
    _checked_add,
)
from ...schema.prepared_array import (
    PreparedJsonArray,
    PreparedJsonArrayBuilder,
    PreparedJsonArrayPool,
    PreparedJsonArrayCapacity,
)
from ...schema.owned_writer import PreparedJsonOutput
from ...cache.index import _prepare_rows


@fieldwise_init
struct HydrationRecordResult(Movable):
    var atom: AtomId
    var outcome: Outcome[HydrationImportOutcome, HydrationError]


@fieldwise_init
struct PreparedHydrationRecord(Movable):
    var atom: AtomId
    var bytes: PreparedJsonOutput

    def into_parts(deinit self) -> Tuple[AtomId, PreparedJsonOutput]:
        return self.atom^, self.bytes^


@fieldwise_init
struct PreparedHydrationRecordResult(Movable):
    var atom: AtomId
    var outcome: Outcome[HydrationImportOutcome, PreparedHydrationError]


@fieldwise_init
struct PreparedHydrationPage(Movable):
    var _records: PreparedJsonArray[PreparedHydrationRecord]
    var _next: Optional[AtomId]

    def records(
        self,
    ) -> Span[mut=False, PreparedHydrationRecord, origin_of(self._records)]:
        return self._records.as_slice()

    def next_cursor(ref self) -> ref[self] Optional[AtomId]:
        return self._next

    def take_record(mut self) -> Optional[PreparedHydrationRecord]:
        return self._records.remove_first()

    def take_records[
        origin: MutOrigin, //
    ](ref[origin] self) -> PreparedHydrationRecordDrain[origin]:
        return PreparedHydrationRecordDrain(Pointer(to=self))

    def into_next_cursor(deinit self) -> Optional[AtomId]:
        return self._next^


@fieldwise_init
struct PreparedHydrationRecordDrain[origin: MutOrigin](Movable):
    var page: Pointer[PreparedHydrationPage, Self.origin]

    def next(mut self) -> Optional[PreparedHydrationRecord]:
        return self.page[].take_record()


@fieldwise_init
struct _PreparedInput(Movable):
    var bytes: PreparedHydrationBytes
    var binding: Optional[Int]

    def into_bytes(deinit self) -> PreparedHydrationBytes:
        return self.bytes^

    def into_parts(deinit self) -> Tuple[PreparedHydrationBytes, Optional[Int]]:
        return self.bytes^, self.binding


@fieldwise_init
struct PreparedHydrationInputPage(Movable, Sized):
    var _records: PreparedJsonArrayBuilder[_PreparedInput]

    def try_push(
        mut self, var bytes: PreparedHydrationBytes
    ) -> Optional[PreparedHydrationBytes]:
        var accepted = self._records.try_push(_PreparedInput(bytes^, None))
        try:
            _ = accepted^.take()
        except input:
            return input^.into_bytes()
        return None

    def __len__(self) -> Int:
        return len(self._records)

    def take_next(mut self) -> Optional[_PreparedInput]:
        return self._records.remove_first()

    def append_routed(mut self, var record: _PreparedInput) raises MemoryError:
        self._records.append(record^)


@fieldwise_init
struct PreparedHydrationImportPage(Movable):
    var _records: PreparedJsonArray[PreparedHydrationRecordResult]

    def results(
        self,
    ) -> Span[
        mut=False, PreparedHydrationRecordResult, origin_of(self._records)
    ]:
        return self._records.as_slice()


struct PreparedHydrationSetCapacity(ImplicitlyCopyable):
    var bindings: Int
    var pages: Int
    var records_per_page: Int
    var bytes_per_atom: Int

    def __init__(
        out self,
        bindings: Int,
        pages: Int,
        records_per_page: Int,
        bytes_per_atom: Int,
    ) raises MemoryError:
        if (
            bindings <= 0
            or pages <= 0
            or records_per_page <= 0
            or bytes_per_atom < 0
        ):
            raise MemoryError(MemoryError.InvalidRange)
        self.bindings = bindings
        self.pages = pages
        self.records_per_page = records_per_page
        self.bytes_per_atom = bytes_per_atom


struct _PageFrames[Tag: AnyType]:
    pass


def page_storage_bytes[
    T: Movable & Deinitable
](capacity: PreparedHydrationSetCapacity) raises MemoryError -> Int:
    var demand = PreparedJsonArrayCapacity(
        capacity.pages, capacity.records_per_page
    ).demand[T]()
    return _checked_add(
        demand.region_bytes,
        PreparedMemory.storage_bytes(
            demand.frames,
            demand.frame_layout.size(),
            max(CACHE_LINE_ALIGNMENT, demand.frame_layout.align()),
        ),
    )


def prepare_page_pool[
    T: Movable & Deinitable, Tag: AnyType
](
    plan: MemoryPlan, capacity: PreparedHydrationSetCapacity
) raises MemoryError -> PreparedJsonArrayPool[T]:
    var demand = PreparedJsonArrayCapacity(
        capacity.pages, capacity.records_per_page
    ).demand[T]()
    var rows = _prepare_rows[T, Tag](
        plan, capacity.pages, capacity.records_per_page
    )
    var frames = plan.partition(
        Partition[_PageFrames[Tag]](
            demand.frames,
            demand.frame_layout.size(),
            max(CACHE_LINE_ALIGNMENT, demand.frame_layout.align()),
        )
    )
    return PreparedJsonArrayPool[T](
        vectors=rows^,
        frames=frames^._seal_backing(),
        elements=capacity.records_per_page,
    )


from std.sys import size_of, align_of
from ...memory.storage import _checked_mul
from ...memory.buffer import PreparedValues
from ...memory.layout import MemoryLayout
from ...schema.prepared_array import PreparedJsonArrayDemand
from ...core.capture import UnsafeAuditedCapture, require_owned_capture


@fieldwise_init
struct PreparedHydrationPageDemand(ImplicitlyCopyable):
    """Physical page/binding domains; external graph frames are separate."""

    var region_bytes: Int
    var binding_layout: MemoryLayout
    var binding_slots: Int
    var record_pages: PreparedJsonArrayDemand
    var input_pages: PreparedJsonArrayDemand
    var result_pages: PreparedJsonArrayDemand


@fieldwise_init
struct HydrationBridgeFrames(ImplicitlyCopyable):
    """Actual supplied frame inventory, not a promise about an unknown recipe.
    """

    var slots: Int
    var layout: MemoryLayout

    def storage_bytes(self) raises MemoryError -> Int:
        return PreparedMemory.storage_bytes(
            self.slots, self.layout.size(), self.layout.alignment()
        )


struct _BindingBytes[B: Movable & Deinitable]:
    pass


struct _RecordPages:
    pass


struct _InputPages:
    pass


struct _ResultPages:
    pass


struct PreparedHydrationStorage[B: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    """Own every finite binding/page buffer and the selected external R frames.

    The stock graph's caller-selected frame capability is retained unchanged.
    Its actual slot layout/count is inspectable; no Rust bridge-cell count is
    claimed for Mojo recipes or application values.
    """

    var bindings: PreparedValues[Self.B]
    var pages: PreparedJsonArrayPool[PreparedHydrationRecord]
    var inputs: PreparedJsonArrayPool[_PreparedInput]
    var outcomes: PreparedJsonArrayPool[PreparedHydrationRecordResult]
    var bridge: PreparedMemory
    var capacity: PreparedHydrationSetCapacity

    def __init__(
        out self,
        var bindings: PreparedValues[Self.B],
        var pages: PreparedJsonArrayPool[PreparedHydrationRecord],
        var inputs: PreparedJsonArrayPool[_PreparedInput],
        var outcomes: PreparedJsonArrayPool[PreparedHydrationRecordResult],
        var bridge: PreparedMemory,
        capacity: PreparedHydrationSetCapacity,
    ):
        self.bindings = bindings^
        self.pages = pages^
        self.inputs = inputs^
        self.outcomes = outcomes^
        self.bridge = bridge^
        self.capacity = capacity

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.B]()
        require_owned_capture[PreparedHydrationRecord]()
        require_owned_capture[_PreparedInput]()
        require_owned_capture[PreparedHydrationRecordResult]()

    @staticmethod
    def demand(
        capacity: PreparedHydrationSetCapacity,
    ) raises MemoryError -> PreparedHydrationPageDemand:
        _ = PreparedHydrationSetCapacity(
            capacity.bindings,
            capacity.pages,
            capacity.records_per_page,
            capacity.bytes_per_atom,
        )
        var binding = MemoryLayout(
            max(1, _checked_mul(capacity.bindings, size_of[Self.B]())),
            max(CACHE_LINE_ALIGNMENT, align_of[Self.B]()),
        )
        var records = PreparedJsonArrayCapacity(
            capacity.pages, capacity.records_per_page
        ).demand[PreparedHydrationRecord]()
        var inputs = PreparedJsonArrayCapacity(
            capacity.pages, capacity.records_per_page
        ).demand[_PreparedInput]()
        var results = PreparedJsonArrayCapacity(
            capacity.pages, capacity.records_per_page
        ).demand[PreparedHydrationRecordResult]()
        var bytes = PreparedMemory.storage_bytes(
            1, binding.size(), binding.alignment()
        )
        bytes = _checked_add(
            bytes, page_storage_bytes[PreparedHydrationRecord](capacity)
        )
        bytes = _checked_add(
            bytes, page_storage_bytes[_PreparedInput](capacity)
        )
        bytes = _checked_add(
            bytes, page_storage_bytes[PreparedHydrationRecordResult](capacity)
        )
        return PreparedHydrationPageDemand(
            bytes, binding, 1, records, inputs, results
        )

    @staticmethod
    def storage_bytes(
        capacity: PreparedHydrationSetCapacity,
    ) raises MemoryError -> Int:
        return Self.demand(capacity).region_bytes

    @staticmethod
    def prepare(
        plan: MemoryPlan,
        capacity: PreparedHydrationSetCapacity,
        bridge: PreparedMemory,
    ) raises MemoryError -> Self:
        var selected = bridge.try_clone()
        var demand = Self.demand(capacity)
        var binding_region = plan.partition(
            Partition[_BindingBytes[Self.B]](
                demand.binding_slots,
                demand.binding_layout.size(),
                demand.binding_layout.alignment(),
            )
        )
        var bindings = PreparedValues[Self.B](
            binding_region._memory, capacity.bindings
        )
        var pages = prepare_page_pool[PreparedHydrationRecord, _RecordPages](
            plan, capacity
        )
        var inputs = prepare_page_pool[_PreparedInput, _InputPages](
            plan, capacity
        )
        var outcomes = prepare_page_pool[
            PreparedHydrationRecordResult, _ResultPages
        ](plan, capacity)
        return Self(bindings^, pages^, inputs^, outcomes^, selected^, capacity)

    def bridge_frames(self) -> HydrationBridgeFrames:
        return HydrationBridgeFrames(
            self.bridge.usage().capacity,
            MemoryLayout(
                self.bridge._unsafe_header[].slot_bytes,
                self.bridge._unsafe_header[].alignment,
            ),
        )

    def validate_bridge_layout[T: AnyType](self) raises MemoryError:
        self.bridge._validate_slot_layout[T]()

    def reserve_page(
        self,
    ) raises MemoryError -> PreparedJsonArrayBuilder[PreparedHydrationRecord]:
        return self.pages.reserve_shared()

    def reserve_input_page(
        self,
    ) raises MemoryError -> PreparedHydrationInputPage:
        return PreparedHydrationInputPage(self.inputs.reserve_shared())

    def reserve_import_page(
        self,
    ) raises MemoryError -> PreparedJsonArrayBuilder[
        PreparedHydrationRecordResult
    ]:
        return self.outcomes.reserve_shared()
