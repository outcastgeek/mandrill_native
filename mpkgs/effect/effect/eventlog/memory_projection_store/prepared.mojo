"""Selected byte leases publish through the existing projection CAS authority."""
from std.utils import Variant
from std.sys import size_of
from ..projection_store import (
    MemoryProjectionStore,
    ProjectionKey,
    ProjectionVersion,
    ProjectionSnapshot,
    ProjectionWrite,
    ProjectionStoreError,
    _ProjectionState,
    ProjectionAccessError,
)
from ..types import JournalCursor
from ...memory.storage import (
    CACHE_LINE_ALIGNMENT,
    PreparedMemory,
    MemoryPlan,
    Partition,
    RegionKey,
    MemoryError,
    Reservation,
    SharedSlot,
    _checked_add,
    _aligned,
)
from ...encoding.bytes import (
    PreparedBytes,
    PreparedBytePool,
    ByteBuffer,
    SharedPreparedBytes,
    _Inventory,
)
from ...memory.layout import MemoryLayout
from ...core.capture import UnsafeAuditedCapture


@fieldwise_init
struct PreparedProjectionCapacity(ImplicitlyCopyable):
    var projections: Int
    var snapshots: Int
    var bytes_per_snapshot: Int
    var identity_bytes_per_key: Int

    def validate(self) raises MemoryError:
        if (
            self.projections <= 0
            or self.snapshots <= 0
            or self.bytes_per_snapshot < 0
            or self.identity_bytes_per_key < 0
        ):
            raise MemoryError(MemoryError.InvalidLayout)

    def storage_bytes[projections: Int](self) raises MemoryError -> Int:
        self.validate()
        if self.projections != projections:
            raise MemoryError(MemoryError.InvalidLayout)
        var total = PreparedMemory.storage_bytes(0, 0)
        total = _checked_add(
            _aligned(total, CACHE_LINE_ALIGNMENT),
            Partition[_Bytes](
                self.snapshots, self.bytes_per_snapshot
            ).storage_bytes(),
        )
        total = _checked_add(
            _aligned(total, CACHE_LINE_ALIGNMENT),
            Partition[_Cells](
                self.snapshots, size_of[ByteBuffer]()
            ).storage_bytes(),
        )
        var layout = Self.control_layout[projections]()
        return _checked_add(
            total,
            PreparedMemory.storage_bytes(
                _checked_add(self.snapshots, 2),
                layout.size(),
                max(CACHE_LINE_ALIGNMENT, layout.alignment()),
            ),
        )

    @staticmethod
    def control_layout[projections: Int]() -> MemoryLayout:
        return (
            MemoryLayout.of[_ProjectionState[PreparedBytes, projections]]()
            .maximum(MemoryLayout.of[_Inventory]())
            .maximum(MemoryLayout.of[PreparedBytes]())
        )


struct PreparedProjectionError(Movable):
    var _arm: Variant[ProjectionStoreError, MemoryError]

    def __init__(out self, var arm: Variant[ProjectionStoreError, MemoryError]):
        self._arm = arm^

    @staticmethod
    def store(error: ProjectionStoreError) -> Self:
        if error.memory_failure():
            return Self.memory(error.memory_failure().value())
        return Self(error.copy())

    @staticmethod
    def memory(error: MemoryError) -> Self:
        return Self(error.copy())

    def is_memory(self) -> Bool:
        return self._arm.isa[MemoryError]()

    def is_store(self) -> Bool:
        return self._arm.isa[ProjectionStoreError]()

    def memory_failure(self) -> Optional[MemoryError]:
        if self.is_memory():
            return self._arm[MemoryError].copy()
        return None

    def store_failure(self) -> Optional[ProjectionStoreError]:
        if self.is_store():
            return self._arm[ProjectionStoreError].copy()
        return None


@fieldwise_init
struct PreparedProjectionReservation(Movable):
    var bytes: PreparedBytes
    var publication: Reservation[PreparedBytes]

    def extend_from_slice(
        mut self, input: Span[mut=False, UInt8, _]
    ) raises MemoryError:
        self.bytes.extend(input)

    def clear(mut self):
        if self.bytes._slot:
            self.bytes._slot.value().value().clear()

    def as_slice(self) -> Span[mut=False, UInt8, origin_of(self.bytes)]:
        return self.bytes.as_span()

    def capacity(self) -> Int:
        return self.bytes.capacity()

    def _share(deinit self) -> SharedPreparedBytes:
        return SharedPreparedBytes(
            unsafe_bytes=self.publication^.initialize(self.bytes^).share()
        )


@fieldwise_init
struct PreparedProjectionSnapshot(Movable, UnsafeAuditedCapture):
    var key: ProjectionKey
    var version: ProjectionVersion
    var checkpoint: JournalCursor
    var state: SharedPreparedBytes

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.key.try_clone(),
            self.version,
            self.checkpoint,
            self.state.try_clone(),
        )

    @staticmethod
    def _from_raw(var raw: ProjectionSnapshot[PreparedBytes]) -> Self:
        var key, version, checkpoint, state = raw^.into_parts()
        return Self(
            key^, version, checkpoint, SharedPreparedBytes(unsafe_bytes=state^)
        )


@fieldwise_init
struct _Committed(Movable):
    var snapshot: PreparedProjectionSnapshot

    def take(deinit self) -> PreparedProjectionSnapshot:
        return self.snapshot^


@fieldwise_init
struct _Conflict(Movable):
    var snapshot: Optional[PreparedProjectionSnapshot]

    def take(deinit self) -> Optional[PreparedProjectionSnapshot]:
        return self.snapshot^


@fieldwise_init
struct _VersionConflict(ImplicitlyCopyable):
    var version: ProjectionVersion


struct PreparedProjectionWrite(Movable):
    var _arm: Variant[_Committed, _Conflict, _VersionConflict]

    def __init__(
        out self, var arm: Variant[_Committed, _Conflict, _VersionConflict]
    ):
        self._arm = arm^

    def is_committed(self) -> Bool:
        return self._arm.isa[_Committed]()

    def is_conflict(self) -> Bool:
        return self._arm.isa[_Conflict]()

    def is_version_conflict(self) -> Bool:
        return self._arm.isa[_VersionConflict]()

    def committed(
        self,
    ) raises ProjectionAccessError -> ref[
        self._arm[_Committed].snapshot
    ] PreparedProjectionSnapshot:
        if not self.is_committed():
            raise ProjectionAccessError()
        return self._arm[_Committed].snapshot

    def conflict(
        self,
    ) raises ProjectionAccessError -> ref[
        self._arm[_Conflict].snapshot
    ] Optional[PreparedProjectionSnapshot]:
        if not self.is_conflict():
            raise ProjectionAccessError()
        return self._arm[_Conflict].snapshot

    def version(self) -> Optional[ProjectionVersion]:
        if self.is_version_conflict():
            return self._arm[_VersionConflict].version
        return None

    def take_snapshot(deinit self) -> Optional[PreparedProjectionSnapshot]:
        if self.is_committed():
            return self._arm^.unwrap[_Committed]().take()
        if self.is_conflict():
            return self._arm^.unwrap[_Conflict]().take()
        return None


struct _Bytes:
    pass


struct _Cells:
    pass


@fieldwise_init
struct PreparedMemoryProjectionStore[projections: Int](
    Movable, UnsafeAuditedCapture
):
    """Same gated journal authority, plus exact prepared state buffers.

    The plan provisions byte backing and buffer cells. The explicit selected
    controls fund the existing store owner, pool owner and immutable publication
    headers; reserve_snapshot admits the latter before any fold or encoder.
    """

    var base: MemoryProjectionStore[PreparedBytes, Self.projections]
    var snapshots: PreparedBytePool
    var controls: PreparedMemory
    var identity_limit: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    @staticmethod
    def prepare(
        plan: MemoryPlan,
        capacity: PreparedProjectionCapacity,
        controls: PreparedMemory,
    ) raises MemoryError -> Self:
        _ = capacity.storage_bytes[Self.projections]()
        if capacity.projections != Self.projections:
            raise MemoryError(MemoryError.InvalidLayout)
        var base = MemoryProjectionStore[
            PreparedBytes, Self.projections
        ].prepare(controls)
        var bytes = plan.partition(
            Partition[_Bytes](capacity.snapshots, capacity.bytes_per_snapshot)
        )
        var backing = bytes.select(RegionKey[_Bytes]()).try_clone()
        var pool = PreparedBytePool(
            plan.partition(
                Partition[_Cells](capacity.snapshots, size_of[ByteBuffer]())
            ),
            backing,
            controls,
            capacity.bytes_per_snapshot,
        )
        return Self(
            base^, pool^, controls.try_clone(), capacity.identity_bytes_per_key
        )

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.base.try_clone(),
            self.snapshots.try_clone(),
            self.controls.try_clone(),
            self.identity_limit,
        )

    def reserve_snapshot(
        self,
    ) raises MemoryError -> PreparedProjectionReservation:
        var bytes = self.snapshots.checkout()
        var publication = self.controls.reserve[PreparedBytes]()
        return PreparedProjectionReservation(bytes^, publication^)

    def _take(
        self, var next: PreparedProjectionReservation
    ) raises PreparedProjectionError -> SharedPreparedBytes:
        if (
            not next.bytes._slot
            or next.bytes._slot.value()._lease._unsafe_header
            != self.snapshots._inventory.value().buffers._unsafe_memory._unsafe_header
        ):
            raise PreparedProjectionError.memory(
                MemoryError(MemoryError.UnsupportedRunContract)
            )
        return next^._share()

    def _check_key(self, key: ProjectionKey) raises MemoryError:
        var size = _checked_add(
            _checked_add(
                len(key.id.as_bytes()), len(key.stream.journal.as_bytes())
            ),
            len(key.stream.aggregate.as_bytes()),
        )
        if size > self.identity_limit:
            raise MemoryError(
                MemoryError.ValueTooLarge, size, self.identity_limit
            )

    def load(
        self, key: ProjectionKey
    ) raises PreparedProjectionError -> Optional[PreparedProjectionSnapshot]:
        var raw: Optional[ProjectionSnapshot[PreparedBytes]]
        try:
            raw = self.base.load(key)
        except error:
            raise PreparedProjectionError.memory(error)
        if not raw:
            return None
        return PreparedProjectionSnapshot._from_raw(raw.take())

    def finish_snapshot(
        self,
        var key: ProjectionKey,
        version: ProjectionVersion,
        checkpoint: JournalCursor,
        var next: PreparedProjectionReservation,
    ) raises PreparedProjectionError -> PreparedProjectionSnapshot:
        try:
            self._check_key(key)
        except error:
            raise PreparedProjectionError.memory(error)
        var state = self._take(next^)
        return PreparedProjectionSnapshot(key^, version, checkpoint, state^)

    def compare_exchange(
        self,
        var key: ProjectionKey,
        expected: Optional[JournalCursor],
        version: ProjectionVersion,
        checkpoint: JournalCursor,
        var next: PreparedProjectionReservation,
    ) raises PreparedProjectionError -> PreparedProjectionWrite:
        var state = self._take(next^)
        var written: ProjectionWrite[PreparedBytes]
        try:
            written = self.base._compare_exchange_parts(
                key^,
                version,
                checkpoint,
                state^.into_slot(),
                expected,
                self.identity_limit,
            )
        except error:
            if error.code() == ProjectionStoreError.Capacity:
                raise PreparedProjectionError.memory(
                    MemoryError(MemoryError.NoSlot)
                )
            raise PreparedProjectionError.store(error)
        if written.kind() == ProjectionWrite[PreparedBytes].VersionConflict:
            return PreparedProjectionWrite(
                _VersionConflict(written.version().value())
            )
        var kind = written.kind()
        var result = written^.take_snapshot()
        var snapshot: Optional[PreparedProjectionSnapshot] = None
        if result:
            snapshot = PreparedProjectionSnapshot._from_raw(result.take())
        if kind == ProjectionWrite[PreparedBytes].Committed:
            return PreparedProjectionWrite(_Committed(snapshot.take()))
        return PreparedProjectionWrite(_Conflict(snapshot^))


__extension SharedPreparedBytes:
    def into_slot(deinit self) -> SharedSlot[PreparedBytes]:
        return self._unsafe_bytes^
