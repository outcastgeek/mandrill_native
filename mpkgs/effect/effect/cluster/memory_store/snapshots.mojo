"""Prepared inspection retains the canonical journal's bytes and bounded pages."""
from std.utils import Variant
from std.sys import size_of
from std.utils.lock import BlockingScopedLock
from std.builtin.rebind import rebind
from ...core.encoded import EncodedValue, EncodedBytes
from ...core.identity import _ErasedIdentity
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...memory.storage import (
    PreparedMemory,
    MemoryPlan,
    MemoryError,
    SlotPool,
    _checked_add,
    _checked_mul,
)
from ...memory.buffer import PreparedValues
from ...cache.index import CacheList, _prepare_rows, _row_bytes
from ..types import (
    ClusterAddress,
    ClaimToken,
    AcceptancePolicy,
    SavedReply,
    SavedChunk,
    ObserverCursor,
    ClusterError,
    MessageDisposition,
)
from ..activation_table import PreparedClusterActivationCapacity
from ..store import _Message
from .payload import PreparedClusterStoreError


@fieldwise_init
struct PreparedClusterStoreCapacity(Movable):
    var activation: PreparedClusterActivationCapacity
    var records: Int
    var chunks_per_record: Int
    var observers_per_record: Int
    var identity_bytes_per_record: Int
    var identity_bytes_per_observer: Int
    var payloads: Int
    var bytes_per_payload: Int
    var snapshots: Int
    var records_per_page: Int

    def validate(self) raises MemoryError:
        if (
            min(
                self.records,
                self.chunks_per_record,
                self.observers_per_record,
                self.payloads,
                self.snapshots,
                self.records_per_page,
            )
            <= 0
        ):
            raise MemoryError(MemoryError.InvalidLayout)
        if (
            min(
                self.identity_bytes_per_record,
                self.identity_bytes_per_observer,
                self.bytes_per_payload,
            )
            < 0
        ):
            raise MemoryError(MemoryError.InvalidLayout)
        _ = _checked_mul(self.snapshots, self.records_per_page)


@fieldwise_init
struct _Pending:
    pass


@fieldwise_init
struct _Claimed[K: EncodedValue](Movable):
    var token: ClaimToken[Self.K]


@fieldwise_init
struct _Completed(Movable):
    var reply: SavedReply[EncodedBytes]
    var completed_at: Int
    var retained_until: Int


@fieldwise_init
struct _DeadLetter(ImplicitlyCopyable):
    var attempts: UInt32


struct PreparedClusterMessageState[K: EncodedValue](
    Movable, UnsafeAuditedCapture
):
    comptime Arm = Variant[_Pending, _Claimed[Self.K], _Completed, _DeadLetter]
    var _arm: Self.Arm

    def __init__(out self, var arm: Self.Arm):
        self._arm = arm^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.K]()

    @staticmethod
    def pending() -> Self:
        return Self(_Pending())

    @staticmethod
    def claimed(var token: ClaimToken[Self.K]) -> Self:
        return Self(_Claimed[Self.K](token^))

    @staticmethod
    def completed(
        var reply: SavedReply[EncodedBytes],
        completed_at: Int,
        retained_until: Int,
    ) -> Self:
        return Self(_Completed(reply^, completed_at, retained_until))

    @staticmethod
    def dead_letter(attempts: UInt32) -> Self:
        return Self(_DeadLetter(attempts))

    def is_pending(self) -> Bool:
        return self._arm.isa[_Pending]()

    def is_claimed(self) -> Bool:
        return self._arm.isa[_Claimed[Self.K]]()

    def is_completed(self) -> Bool:
        return self._arm.isa[_Completed]()

    def is_dead_letter(self) -> Bool:
        return self._arm.isa[_DeadLetter]()

    def completed_at(self) -> Optional[Int]:
        if self.is_completed():
            return self._arm[_Completed].completed_at
        return None

    def retained_until(self) -> Optional[Int]:
        if self.is_completed():
            return self._arm[_Completed].retained_until
        return None

    def attempts(self) -> Optional[UInt32]:
        if self.is_dead_letter():
            return self._arm[_DeadLetter].attempts
        return None


@fieldwise_init
struct PreparedClusterSnapshot[K: EncodedValue](Movable, UnsafeAuditedCapture):
    var address: ClusterAddress[Self.K]
    var request: Self.K
    var payload: EncodedBytes
    var accepted_at: Int
    var policy: AcceptancePolicy
    var state: PreparedClusterMessageState[Self.K]
    var _chunks: CacheList[SavedChunk[EncodedBytes]]
    var _observers: CacheList[ObserverCursor[Self.K]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.K]()

    def chunk_count(self) -> Int:
        return len(self._chunks)

    def observer_count(self) -> Int:
        return len(self._observers)

    def chunk(
        self, index: Int
    ) raises MemoryError -> ref[self._chunks] SavedChunk[EncodedBytes]:
        if index < 0 or index >= len(self._chunks):
            raise MemoryError(MemoryError.InvalidRange)
        return self._chunks.get(index)

    def observer(
        self, index: Int
    ) raises MemoryError -> ref[self._observers] ObserverCursor[Self.K]:
        if index < 0 or index >= len(self._observers):
            raise MemoryError(MemoryError.InvalidRange)
        return self._observers.get(index)


@fieldwise_init
struct PreparedClusterSnapshots[K: EncodedValue](
    Movable, Sized, UnsafeAuditedCapture
):
    var messages: CacheList[PreparedClusterSnapshot[Self.K]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.K]()

    def __len__(self) -> Int:
        return len(self.messages)

    def get(
        self, index: Int
    ) raises MemoryError -> ref[self.messages] PreparedClusterSnapshot[Self.K]:
        if index < 0 or index >= len(self):
            raise MemoryError(MemoryError.InvalidRange)
        return self.messages.get(index)


@fieldwise_init
struct ProviderMessageScan[K: EncodedValue](Movable):
    var address: ClusterAddress[Self.K]
    var limit: Int

    @staticmethod
    def new(
        var address: ClusterAddress[Self.K], limit: Int
    ) raises ClusterError -> Self:
        if limit <= 0:
            raise ClusterError(ClusterError.CapacityExceeded)
        return Self(address^, limit)


comptime MessageScan = ProviderMessageScan


struct _Chunks:
    pass


struct _Cursors:
    pass


struct _Scans:
    pass


struct _Claims:
    pass


from .claims import PreparedClusterClaim


@fieldwise_init
struct PreparedClusterSnapshotMemory[
    K: EncodedValue, chunk_width: Int, observer_width: Int
](Movable):
    var chunks: SlotPool[PreparedValues[SavedChunk[EncodedBytes]]]
    var cursors: SlotPool[PreparedValues[ObserverCursor[Self.K]]]
    var claims: SlotPool[PreparedValues[PreparedClusterClaim[Self.K]]]
    var scans: SlotPool[PreparedValues[PreparedClusterSnapshot[Self.K]]]
    var width: Int

    @staticmethod
    def storage_bytes(
        capacity: PreparedClusterStoreCapacity,
    ) raises MemoryError -> Int:
        capacity.validate()
        if (
            capacity.chunks_per_record != Self.chunk_width
            or capacity.observers_per_record != Self.observer_width
        ):
            raise MemoryError(MemoryError.InvalidLayout)
        var records = _checked_mul(
            capacity.snapshots, capacity.records_per_page
        )
        var total = _row_bytes[SavedChunk[EncodedBytes]](
            records, Self.chunk_width
        )
        total = _checked_add(
            total,
            _row_bytes[ObserverCursor[Self.K]](records, Self.observer_width),
        )
        total = _checked_add(
            total,
            _row_bytes[PreparedClusterClaim[Self.K]](
                capacity.snapshots, capacity.records_per_page
            ),
        )
        return _checked_add(
            total,
            _row_bytes[PreparedClusterSnapshot[Self.K]](
                capacity.snapshots, capacity.records_per_page
            ),
        )

    @staticmethod
    def prepare(
        plan: MemoryPlan, capacity: PreparedClusterStoreCapacity
    ) raises MemoryError -> Self:
        _ = Self.storage_bytes(capacity)
        var records = _checked_mul(
            capacity.snapshots, capacity.records_per_page
        )
        return Self(
            _prepare_rows[SavedChunk[EncodedBytes], _Chunks](
                plan, records, Self.chunk_width
            ),
            _prepare_rows[ObserverCursor[Self.K], _Cursors](
                plan, records, Self.observer_width
            ),
            _prepare_rows[PreparedClusterClaim[Self.K], _Claims](
                plan, capacity.snapshots, capacity.records_per_page
            ),
            _prepare_rows[PreparedClusterSnapshot[Self.K], _Scans](
                plan, capacity.snapshots, capacity.records_per_page
            ),
            capacity.records_per_page,
        )

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.chunks.try_clone(),
            self.cursors.try_clone(),
            self.claims.try_clone(),
            self.scans.try_clone(),
            self.width,
        )

    def snapshot(
        self,
        record: _Message[
            Self.K, EncodedBytes, Self.chunk_width, Self.observer_width
        ],
    ) raises MemoryError -> PreparedClusterSnapshot[Self.K]:
        comptime assert Self.K == _ErasedIdentity, (
            "prepared snapshots require canonical role-checked cluster"
            " identities"
        )
        var cursors = CacheList[ObserverCursor[Self.K]].checkout(self.cursors)
        # The live index is finite; select the next identifier by bytes without
        # allocating a temporary ordering vector or retaining another owner.
        var previous = -1
        for _ in range(Self.observer_width):
            var selected = -1
            for index in range(Self.observer_width):
                if not record.observer_table[index]:
                    continue
                if previous >= 0 and not _observer_less(
                    record.observer_table[previous].value().identity,
                    record.observer_table[index].value().identity,
                ):
                    continue
                if selected < 0 or _observer_less(
                    record.observer_table[index].value().identity,
                    record.observer_table[selected].value().identity,
                ):
                    selected = index
            if selected < 0:
                break
            cursors.append(record.observer_table[selected].value().try_clone())
            previous = selected
        var state: PreparedClusterMessageState[Self.K]
        if record.disposition == MessageDisposition.Pending:
            state = .pending()
        elif record.disposition == MessageDisposition.Claimed:
            state = .claimed(record.token.value().try_clone())
        elif record.disposition == MessageDisposition.Completed:
            state = .completed(
                SavedReply(record.reply_kind, record.reply.value().try_clone()),
                record.completed_at,
                record.retained_until,
            )
        else:
            state = .dead_letter(record.attempts)
        var history = CacheList[SavedChunk[EncodedBytes]].checkout(self.chunks)
        for index in range(record.chunk_count):
            history.append(record.chunk_table[index].value().try_clone())
        return PreparedClusterSnapshot(
            record.request.address.try_clone(),
            record.request.identity.try_clone(),
            record.request.payload.try_clone(),
            record.request.accepted_at,
            record.request.policy,
            state^,
            history^,
            cursors^,
        )


def _observer_less[K: EncodedValue](left: K, right: K) -> Bool:
    comptime assert K == _ErasedIdentity
    var a = rebind[_ErasedIdentity](left).as_bytes()
    var b = rebind[_ErasedIdentity](right).as_bytes()
    for index in range(min(len(a), len(b))):
        if a[index] != b[index]:
            return a[index] < b[index]
    return len(a) < len(b)


from .prepared import MemoryClusterMessageStore


__extension PreparedClusterStoreCapacity:
    def storage_bytes[
        K: EncodedValue,
        records: Int,
        addresses: Int,
        chunks: Int,
        observers: Int,
    ](self) raises MemoryError -> Int:
        self.validate()
        if (
            self.records != records
            or self.chunks_per_record != chunks
            or self.observers_per_record != observers
            or self.activation.addresses() != UInt(addresses)
        ):
            raise MemoryError(MemoryError.InvalidLayout)
        var selected = MemoryClusterMessageStore[
            K, records, addresses, chunks, observers
        ].storage_bytes(
            self.payloads,
            self.bytes_per_payload,
            _checked_mul(self.snapshots, self.records_per_page),
        )
        return _checked_add(
            selected,
            PreparedClusterSnapshotMemory[K, chunks, observers].storage_bytes(
                self
            ),
        )


__extension MemoryClusterMessageStore:
    def inspect_prepared_now(
        self, address: ClusterAddress[Self.K], request: Self.K
    ) raises PreparedClusterStoreError -> Optional[
        PreparedClusterSnapshot[Self.K]
    ]:
        if not self.snapshots:
            raise PreparedClusterStoreError.memory(
                MemoryError(MemoryError.UnsupportedRunContract)
            )
        var state = self.base._state._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=state[].gate)):
            for index in range(Self.records):
                if case .some(ref record) = state[].messages[index]:
                    if record.request.address.equals(
                        address
                    ) and record.request.identity.equals(request):
                        try:
                            return self.snapshots.value().snapshot(record)
                        except error:
                            raise PreparedClusterStoreError.memory(error)
            return None

    def scan_prepared_now(
        self, scan: MessageScan[Self.K]
    ) raises PreparedClusterStoreError -> PreparedClusterSnapshots[Self.K]:
        if not self.snapshots:
            raise PreparedClusterStoreError.memory(
                MemoryError(MemoryError.UnsupportedRunContract)
            )
        var state = self.base._state._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=state[].gate)):
            var page: CacheList[PreparedClusterSnapshot[Self.K]]
            try:
                page = CacheList[PreparedClusterSnapshot[Self.K]].checkout(
                    self.snapshots.value().scans
                )
            except error:
                raise PreparedClusterStoreError.memory(error)
            if scan.limit <= 0 or scan.limit > page.remaining():
                raise PreparedClusterStoreError.store(
                    ClusterError(ClusterError.CapacityExceeded)
                )
            var previous = UInt64(0)
            for _ in range(scan.limit):
                var selected = -1
                var next = UInt64.max
                for index in range(Self.records):
                    if case .some(ref record) = state[].messages[index]:
                        if (
                            record.request.address.equals(scan.address)
                            and record.order > previous
                            and (selected < 0 or record.order < next)
                        ):
                            selected = index
                            next = record.order
                if selected < 0:
                    break
                try:
                    page.append(
                        self.snapshots.value().snapshot(
                            state[].messages[selected].value()
                        )
                    )
                except error:
                    raise PreparedClusterStoreError.memory(error)
                previous = next
            return PreparedClusterSnapshots(page^)


@fieldwise_init
struct MessageInspection[K: EncodedValue](Movable, Sized, UnsafeAuditedCapture):
    var messages: CacheList[SavedMessage[Self.K]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.K]()

    def __len__(self) -> Int:
        return len(self.messages)

    def get(
        self, index: Int
    ) raises MemoryError -> ref[self.messages] SavedMessage[Self.K]:
        if index < 0 or index >= len(self.messages):
            raise MemoryError(MemoryError.InvalidRange)
        return self.messages.get(index)


from ...core.computation import Effect, EffectConstruction, Exit, HasMemory
from ...core.outcome import FailureReason


@fieldwise_init
struct _Inspect[K: EncodedValue, n: Int, a: Int, c: Int, o: Int](
    Movable, UnsafeAuditedCapture
):
    var store: MemoryClusterMessageStore[Self.K, Self.n, Self.a, Self.c, Self.o]
    var address: ClusterAddress[Self.K]
    var request: Self.K

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.K]()


@fieldwise_init
struct _Scan[K: EncodedValue, n: Int, a: Int, c: Int, o: Int](
    Movable, UnsafeAuditedCapture
):
    var store: MemoryClusterMessageStore[Self.K, Self.n, Self.a, Self.c, Self.o]
    var scan: MessageScan[Self.K]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.K]()


def _inspect[
    K: EncodedValue, n: Int, a: Int, c: Int, o: Int, R: HasMemory
](capture: _Inspect[K, n, a, c, o], mut environment: R) -> Exit[
    Optional[PreparedClusterSnapshot[K]], PreparedClusterStoreError
]:
    try:
        return .success(
            capture.store.inspect_prepared_now(capture.address, capture.request)
        )
    except error:
        return .failure(
            FailureReason[PreparedClusterStoreError].expected(error^)
        )


def _scan[
    K: EncodedValue, n: Int, a: Int, c: Int, o: Int, R: HasMemory
](capture: _Scan[K, n, a, c, o], mut environment: R) -> Exit[
    PreparedClusterSnapshots[K], PreparedClusterStoreError
]:
    try:
        return .success(capture.store.scan_prepared_now(capture.scan))
    except error:
        return .failure(
            FailureReason[PreparedClusterStoreError].expected(error^)
        )


__extension MemoryClusterMessageStore:
    def inspect_prepared[
        R: HasMemory
    ](
        self,
        construction: EffectConstruction[PreparedClusterStoreError, R],
        var address: ClusterAddress[Self.K],
        var request: Self.K,
    ) -> Effect[
        Optional[PreparedClusterSnapshot[Self.K]], PreparedClusterStoreError, R
    ]:
        try:
            var capture = _Inspect(self.try_clone(), address^, request^)
            return .leaf_reason_with_storage[
                _Inspect[
                    Self.K,
                    Self.records,
                    Self.addresses,
                    Self.chunks,
                    Self.observers,
                ],
                _inspect[
                    Self.K,
                    Self.records,
                    Self.addresses,
                    Self.chunks,
                    Self.observers,
                    R,
                ],
            ](construction, capture^)
        except error:
            return .refused(error^, construction._on_memory)

    def scan_prepared[
        R: HasMemory
    ](
        self,
        construction: EffectConstruction[PreparedClusterStoreError, R],
        var scan: MessageScan[Self.K],
    ) -> Effect[PreparedClusterSnapshots[Self.K], PreparedClusterStoreError, R]:
        try:
            var capture = _Scan(self.try_clone(), scan^)
            return .leaf_reason_with_storage[
                _Scan[
                    Self.K,
                    Self.records,
                    Self.addresses,
                    Self.chunks,
                    Self.observers,
                ],
                _scan[
                    Self.K,
                    Self.records,
                    Self.addresses,
                    Self.chunks,
                    Self.observers,
                    R,
                ],
            ](construction, capture^)
        except error:
            return .refused(error^, construction._on_memory)


@fieldwise_init
struct SavedMessage[K: EncodedValue](Movable, UnsafeAuditedCapture):
    var address: ClusterAddress[Self.K]
    var request: Self.K
    var payload: EncodedBytes
    var accepted_at: Int
    var policy: AcceptancePolicy
    var state: PreparedClusterMessageState[Self.K]
    var chunks: CacheList[SavedChunk[EncodedBytes]]
    var observers: CacheList[ObserverCursor[Self.K]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.K]()


__extension PreparedClusterSnapshot:
    def into_parts(
        deinit self,
    ) -> Tuple[
        ClusterAddress[Self.K],
        Self.K,
        EncodedBytes,
        Int,
        AcceptancePolicy,
        PreparedClusterMessageState[Self.K],
        CacheList[SavedChunk[EncodedBytes]],
        CacheList[ObserverCursor[Self.K]],
    ]:
        return (
            self.address^,
            self.request^,
            self.payload^,
            self.accepted_at,
            self.policy,
            self.state^,
            self._chunks^,
            self._observers^,
        )


def _ordinary_snapshot[
    K: EncodedValue
](
    var source: PreparedClusterSnapshot[K], memory: PreparedMemory
) raises MemoryError -> SavedMessage[K]:
    var chunks = CacheList[SavedChunk[EncodedBytes]](memory)
    var observers = CacheList[ObserverCursor[K]](memory)
    chunks.try_reserve_additional(source.chunk_count())
    observers.try_reserve_additional(source.observer_count())
    var address, request, payload, accepted_at, policy, state, old_chunks, old_observers = (
        source^.into_parts()
    )
    while len(old_chunks):
        var item = old_chunks.pop_front()
        chunks.push_reserved(item.take())
    while len(old_observers):
        var item = old_observers.pop_front()
        observers.push_reserved(item.take())
    return SavedMessage(
        address^,
        request^,
        payload^,
        accepted_at,
        policy,
        state^,
        chunks^,
        observers^,
    )


def _inspect_owned[
    K: EncodedValue, n: Int, a: Int, c: Int, o: Int, R: HasMemory
](capture: _Inspect[K, n, a, c, o], mut environment: R) -> Exit[
    Optional[SavedMessage[K]], PreparedClusterStoreError
]:
    var prepared: Optional[PreparedClusterSnapshot[K]]
    try:
        prepared = capture.store.inspect_prepared_now(
            capture.address, capture.request
        )
    except error:
        return .failure(.expected(error^))
    if not prepared:
        return .success(None)
    try:
        return .success(
            Optional(_ordinary_snapshot(prepared.take(), environment.memory()))
        )
    except error:
        return .failure(.expected(PreparedClusterStoreError.memory(error)))


def _scan_owned[
    K: EncodedValue, n: Int, a: Int, c: Int, o: Int, R: HasMemory
](capture: _Scan[K, n, a, c, o], mut environment: R) -> Exit[
    MessageInspection[K], PreparedClusterStoreError
]:
    var prepared: PreparedClusterSnapshots[K]
    try:
        prepared = capture.store.scan_prepared_now(capture.scan)
    except error:
        return .failure(.expected(error^))
    try:
        var messages = CacheList[SavedMessage[K]](environment.memory())
        messages.try_reserve_additional(len(prepared))
        while len(prepared):
            var item = prepared.messages.pop_front()
            messages.push_reserved(
                _ordinary_snapshot(item.take(), environment.memory())
            )
        return .success(MessageInspection(messages^))
    except error:
        return .failure(.expected(PreparedClusterStoreError.memory(error)))


__extension MemoryClusterMessageStore:
    def inspect[
        R: HasMemory
    ](
        self,
        construction: EffectConstruction[PreparedClusterStoreError, R],
        var address: ClusterAddress[Self.K],
        var request: Self.K,
    ) -> Effect[Optional[SavedMessage[Self.K]], PreparedClusterStoreError, R]:
        try:
            var capture = _Inspect(self.try_clone(), address^, request^)
            return .leaf_reason_with_storage[
                _Inspect[
                    Self.K,
                    Self.records,
                    Self.addresses,
                    Self.chunks,
                    Self.observers,
                ],
                _inspect_owned[
                    Self.K,
                    Self.records,
                    Self.addresses,
                    Self.chunks,
                    Self.observers,
                    R,
                ],
            ](construction, capture^)
        except error:
            return .refused(error^, construction._on_memory)

    def scan[
        R: HasMemory
    ](
        self,
        construction: EffectConstruction[PreparedClusterStoreError, R],
        var scan: MessageScan[Self.K],
    ) -> Effect[MessageInspection[Self.K], PreparedClusterStoreError, R]:
        try:
            var capture = _Scan(self.try_clone(), scan^)
            return .leaf_reason_with_storage[
                _Scan[
                    Self.K,
                    Self.records,
                    Self.addresses,
                    Self.chunks,
                    Self.observers,
                ],
                _scan_owned[
                    Self.K,
                    Self.records,
                    Self.addresses,
                    Self.chunks,
                    Self.observers,
                    R,
                ],
            ](construction, capture^)
        except error:
            return .refused(error^, construction._on_memory)


def _borrow_values[
    T: Movable & Deinitable
](values: CacheList[T]) -> Span[mut=False, T, origin_of(values)]:
    if not len(values):
        return Span[mut=False, T, origin_of(values)]()
    # Both CacheList storage arms own a contiguous initialized prefix.
    return Span(unsafe_ptr=Pointer(to=values.get(0)), length=len(values))


__extension PreparedClusterSnapshot:
    def chunks(
        self,
    ) -> Span[mut=False, SavedChunk[EncodedBytes], origin_of(self._chunks)]:
        return _borrow_values(self._chunks)

    def observers(
        self,
    ) -> Span[mut=False, ObserverCursor[Self.K], origin_of(self._observers)]:
        return _borrow_values(self._observers)


__extension PreparedClusterSnapshots:
    def as_slice(
        self,
    ) -> Span[
        mut=False, PreparedClusterSnapshot[Self.K], origin_of(self.messages)
    ]:
        return _borrow_values(self.messages)
