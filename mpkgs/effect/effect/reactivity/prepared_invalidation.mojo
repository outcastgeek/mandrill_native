"""Stable-key invalidation with admitted revision changes before notification."""
from std.utils.lock import BlockingSpinLock, BlockingScopedLock
from std.utils import Variant
from std.builtin.rebind import rebind_var
from std.sys import size_of
from ..core.capture import UnsafeAuditedCapture
from ..core.capture import require_owned_capture
from ..runtime.poll import PendingOperation
from ..core.outcome import Outcome
from ..data.primary_key import KeyDomain, StableKey
from ..memory.storage import (
    PreparedMemory,
    MemoryError,
    BufferLease,
    SharedSlot,
    SlotLease,
    Reservation,
    SlotPool,
    PoolLease,
    MemoryPlan,
    Partition,
    _checked_add,
    _checked_mul,
)
from ..memory.buffer import PreparedValues
from ..memory.layout import MemoryLayout
from ..concurrent.queue import BoundedQueueCapacity
from ..concurrent.pub_sub import (
    PreparedPubSub,
    PreparedSubscription,
    PreparedPublication,
    PreparedPublish,
    PubSubError,
    PubSubOverflow,
    PubSubShutdown,
    PublishReport,
    ReplayPolicy,
    PubSubOptions,
    PreparedPubSubCapacity,
    PreparedPubSubError,
)
from ..runtime.poll import RunContext


struct InvalidationKey(Movable, UnsafeAuditedCapture):
    var _unsafe_bytes: SharedSlot[BufferLease]

    @staticmethod
    @inline(.always)
    def audit_capture():
        # Canonical immutable identity bytes retain their admitted allocation.
        pass

    def __init__(out self, *, var unsafe_bytes: SharedSlot[BufferLease]):
        self._unsafe_bytes = unsafe_bytes^

    @staticmethod
    def from_stable[D: KeyDomain](var key: StableKey[D]) -> Self:
        return Self(unsafe_bytes=key^.into_bytes())

    def try_clone(self) raises MemoryError -> Self:
        return Self(unsafe_bytes=self._unsafe_bytes.try_clone())

    def as_bytes(self) -> Span[mut=False, UInt8, origin_of(self)]:
        return Span(
            unsafe_ptr=Pointer[UInt8, origin_of(self)](
                unsafe_from_address=self._unsafe_bytes.value().address()
            ),
            length=len(self._unsafe_bytes.value()),
        )

    def equals(self, other: Self) -> Bool:
        var left = self.as_bytes()
        var right = other.as_bytes()
        if len(left) != len(right):
            return False
        for index in range(len(left)):
            if left[index] != right[index]:
                return False
        return True

    def less(self, other: Self) -> Bool:
        var left = self.as_bytes()
        var right = other.as_bytes()
        for index in range(min(len(left), len(right))):
            if left[index] != right[index]:
                return left[index] < right[index]
        return len(left) < len(right)


def _less(left: InvalidationKey, right: InvalidationKey) -> Bool:
    return left.less(right)


struct InvalidationKeys(Movable, UnsafeAuditedCapture):
    var _unsafe_owner: SharedSlot[PreparedValues[InvalidationKey]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        *,
        var unsafe_owner: SharedSlot[PreparedValues[InvalidationKey]],
    ):
        self._unsafe_owner = unsafe_owner^

    @staticmethod
    def prepare(
        keys: Span[mut=False, InvalidationKey, _],
        memory: PreparedMemory,
        limit: Int,
        bytes_per_key: Int,
    ) raises MemoryError -> Self:
        if limit <= 0 or bytes_per_key < 0:
            raise MemoryError(MemoryError.InvalidRange)
        var slot = memory.reserve[PreparedValues[InvalidationKey]]()
        var values = PreparedValues[InvalidationKey](
            memory, min(len(keys), limit)
        )
        for source_index in range(len(keys)):
            ref key = keys[source_index]
            if len(key.as_bytes()) > bytes_per_key:
                raise MemoryError(
                    MemoryError.ValueTooLarge,
                    len(key.as_bytes()),
                    bytes_per_key,
                )
            var present = False
            for index in range(len(values)):
                if values._unsafe_at(index).equals(key):
                    present = True
                    break
            if not present:
                if len(values) == limit:
                    raise MemoryError(MemoryError.CollectionReservationFailed)
                values.append(key.try_clone())
        var ordered = values.mutable_span()
        # Stock sort requires Copyable, but checked key ownership cloning can
        # refuse. Move handles with the stock span swap instead of inventing
        # an infallible owner clone or allocating a temporary system list.
        for index in range(1, len(ordered)):
            var position = index
            while position > 0 and ordered[position].less(
                ordered[position - 1]
            ):
                ordered.unsafe_swap_elements(position, position - 1)
                position -= 1
        _ = ordered
        return Self(unsafe_owner=slot^.initialize(values^).share())

    def try_clone(self) raises MemoryError -> Self:
        return Self(unsafe_owner=self._unsafe_owner.try_clone())

    def __deinit__(deinit self):
        # Atomically consume the last alias; pooled rows must be empty on return.
        if case .some(var last) = self._unsafe_owner^.into_last():
            while case .some(var key) = last.value().pop():
                _ = key^
            _ = last^

    @staticmethod
    def from_admitted(
        keys: Span[mut=False, InvalidationKey, _],
        var slot: Reservation[PreparedValues[InvalidationKey]],
        var values: PreparedValues[InvalidationKey],
    ) raises MemoryError -> Self:
        """Normalize into already admitted query/dependency snapshot storage."""
        for source_index in range(len(keys)):
            ref key = keys[source_index]
            var present = False
            for index in range(len(values)):
                if values._unsafe_at(index).equals(key):
                    present = True
                    break
            if not present:
                if len(values) == values.capacity():
                    raise MemoryError(MemoryError.NoSlot)
                values.append(key.try_clone())
        var ordered = values.mutable_span()
        for index in range(1, len(ordered)):
            var position = index
            while position > 0 and ordered[position].less(
                ordered[position - 1]
            ):
                ordered.unsafe_swap_elements(position, position - 1)
                position -= 1
        _ = ordered
        return Self(unsafe_owner=slot^.initialize(values^).share())

    @staticmethod
    def from_admitted_iter[
        I: IterableOwned & Deinitable
    ](
        var keys: I,
        var slot: Reservation[PreparedValues[InvalidationKey]],
        var values: PreparedValues[InvalidationKey],
    ) raises MemoryError -> Self:
        comptime assert (
            I.IteratorOwnedType.Element == InvalidationKey
        ), "dependency input must yield owned stable invalidation keys"
        for key in keys^:
            var exact = rebind_var[InvalidationKey](key^)
            var present = False
            for index in range(len(values)):
                if values._unsafe_at(index).equals(exact):
                    present = True
                    break
            if not present:
                if len(values) == values.capacity():
                    raise MemoryError(MemoryError.NoSlot)
                values._unsafe_append_reserved(exact^)
        var ordered = values.mutable_span()
        for index in range(1, len(ordered)):
            var position = index
            while position > 0 and ordered[position].less(
                ordered[position - 1]
            ):
                ordered.unsafe_swap_elements(position, position - 1)
                position -= 1
        _ = ordered
        return Self(unsafe_owner=slot^.initialize(values^).share())

    @staticmethod
    def from_pool(
        keys: Span[mut=False, InvalidationKey, _],
        var row: PoolLease[PreparedValues[InvalidationKey]],
        bytes_per_key: Int,
    ) raises MemoryError -> Self:
        var scratch = _BatchScratch(row^)
        for source_index in range(len(keys)):
            ref key = keys[source_index]
            if len(key.as_bytes()) > bytes_per_key:
                raise MemoryError(
                    MemoryError.ValueTooLarge,
                    len(key.as_bytes()),
                    bytes_per_key,
                )
            ref values = scratch.row.value().value()
            var present = False
            for index in range(len(values)):
                if values._unsafe_at(index).equals(key):
                    present = True
                    break
            if not present:
                if len(values) == values.capacity():
                    raise MemoryError(MemoryError.CollectionReservationFailed)
                values._unsafe_append_reserved(key.try_clone())
        var ordered = scratch.row.value().value().mutable_span()
        for index in range(1, len(ordered)):
            var position = index
            while position > 0 and ordered[position].less(
                ordered[position - 1]
            ):
                ordered.unsafe_swap_elements(position, position - 1)
                position -= 1
        _ = ordered
        return Self(unsafe_owner=scratch.row.take().share())

    @staticmethod
    def from_pool_iter[
        I: IterableOwned & Deinitable
    ](
        var keys: I,
        var row: PoolLease[PreparedValues[InvalidationKey]],
        bytes_per_key: Int,
    ) raises MemoryError -> Self:
        comptime assert (
            I.IteratorOwnedType.Element == InvalidationKey
        ), "invalidation input must yield owned stable keys"
        var scratch = _BatchScratch(row^)
        for key in keys^:
            var exact = rebind_var[InvalidationKey](key^)
            if len(exact.as_bytes()) > bytes_per_key:
                raise MemoryError(
                    MemoryError.ValueTooLarge,
                    len(exact.as_bytes()),
                    bytes_per_key,
                )
            ref values = scratch.row.value().value()
            var present = False
            for index in range(len(values)):
                if values._unsafe_at(index).equals(exact):
                    present = True
                    break
            if not present:
                if len(values) == values.capacity():
                    raise MemoryError(MemoryError.NoSlot)
                values._unsafe_append_reserved(exact^)
        var ordered = scratch.row.value().value().mutable_span()
        for index in range(1, len(ordered)):
            var position = index
            while position > 0 and ordered[position].less(
                ordered[position - 1]
            ):
                ordered.unsafe_swap_elements(position, position - 1)
                position -= 1
        _ = ordered
        return Self(unsafe_owner=scratch.row.take().share())

    def size(self) -> Int:
        return len(self._unsafe_owner.value())

    def _unsafe_key(
        self, index: Int
    ) -> ref[
        PreparedValues[InvalidationKey]._InteriorOrigin[
            origin_of(self._unsafe_owner.value())
        ]
    ] InvalidationKey:
        return self._unsafe_owner.value()._unsafe_at(index)

    def as_span(
        self,
    ) -> Span[
        mut=False,
        InvalidationKey,
        PreparedValues[InvalidationKey]._InteriorOrigin[
            origin_of(self._unsafe_owner.value())
        ],
    ]:
        return self._unsafe_owner.value().as_span()

    def contains(self, key: InvalidationKey) -> Bool:
        for index in range(self.size()):
            if self._unsafe_key(index).equals(key):
                return True
        return False


@fieldwise_init
struct _BatchScratch(Movable):
    var row: Optional[PoolLease[PreparedValues[InvalidationKey]]]

    def __deinit__(deinit self):
        if self.row:
            while case .some(var key) = self.row.value().value().pop():
                _ = key^
        _ = self.row^


@fieldwise_init
struct PreparedInvalidationBatch(Movable, UnsafeAuditedCapture):
    var revision: UInt64
    var keys: InvalidationKeys

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass


struct PreparedInvalidationCapacity(ImplicitlyCopyable, Movable):
    var keys: Int
    var keys_per_batch: Int
    var bytes_per_key: Int
    var replay: ReplayPolicy
    var delivery: Optional[PreparedPubSubCapacity]
    var buffer: Optional[BoundedQueueCapacity]
    var overflow: PubSubOverflow

    def __init__(
        out self,
        keys: Int,
        keys_per_batch: Int,
        bytes_per_key: Int,
        replay: ReplayPolicy = ReplayPolicy.none(),
    ):
        self.keys = keys
        self.keys_per_batch = keys_per_batch
        self.bytes_per_key = bytes_per_key
        self.replay = replay
        self.delivery = None
        self.buffer = None
        self.overflow = PubSubOverflow.drop_oldest

    def __init__(
        out self,
        keys: Int,
        keys_per_batch: Int,
        bytes_per_key: Int,
        delivery: PreparedPubSubCapacity,
        buffer: BoundedQueueCapacity,
        overflow: PubSubOverflow,
        replay: ReplayPolicy,
    ):
        self.keys = keys
        self.keys_per_batch = keys_per_batch
        self.bytes_per_key = bytes_per_key
        self.delivery = delivery
        self.buffer = buffer
        self.overflow = overflow
        self.replay = replay

    def options(self) raises PreparedInvalidationError -> PubSubOptions:
        if not self.buffer or not self.delivery:
            raise PreparedInvalidationError.from_memory(
                MemoryError(MemoryError.MissingRuntimeStorage)
            )
        if self.overflow.code == PubSubOverflow.backpressure.code:
            raise PreparedInvalidationError.from_delivery(
                PubSubError(PubSubError.invalid_policy, None)
            )
        return PubSubOptions(self.buffer.value(), self.overflow, self.replay)

    def storage_bytes(self) raises PreparedInvalidationError -> Int:
        var options = self.options()
        if self.keys <= 0 or self.keys_per_batch <= 0 or self.bytes_per_key < 0:
            raise PreparedInvalidationError.from_memory(
                MemoryError(MemoryError.InvalidLayout)
            )
        var delivery = self.delivery.value()
        if delivery.payloads == 0:
            raise PreparedInvalidationError.from_memory(
                MemoryError(MemoryError.InvalidLayout)
            )
        var native: Int
        try:
            native = (
                PreparedPubSub[PreparedInvalidationBatch]
                .demand(options, delivery)
                .region_bytes
            )
        except error:
            raise PreparedInvalidationError.from_prepared_delivery(error^)
        try:
            var count = _physical_count(delivery.payloads)
            var publishers = _physical_count(delivery.publishers)
            var total = PreparedMemory.storage_bytes(1, size_of[_State]())
            total = _checked_add(
                total,
                PreparedMemory.storage_bytes(
                    1, max(1, _checked_mul(self.keys, size_of[_Revision]()))
                ),
            )
            total = _checked_add(
                total, _batch_region_bytes(count, self.keys_per_batch)
            )
            total = _checked_add(
                total,
                PreparedMemory.storage_bytes(
                    _checked_mul(publishers, self.keys_per_batch),
                    size_of[_Update](),
                ),
            )
            return _checked_add(total, native)
        except error:
            raise PreparedInvalidationError.from_memory(error^)


struct PreparedInvalidationError(Movable, Writable):
    comptime Memory = 1
    comptime Delivery = 2
    comptime RevisionExhausted = 3
    var _arm: Variant[MemoryError, PubSubError, NoneType]

    def __init__(
        out self, var arm: Variant[MemoryError, PubSubError, NoneType]
    ):
        self._arm = arm^

    @staticmethod
    def from_memory(var error: MemoryError) -> Self:
        return Self(Variant[MemoryError, PubSubError, NoneType](error^))

    @staticmethod
    def revision_exhausted() -> Self:
        var empty: NoneType = None
        return Self(Variant[MemoryError, PubSubError, NoneType](empty))

    @staticmethod
    def from_delivery(var error: PubSubError) -> Self:
        if error.code == PubSubError.memory_refused and error.memory:
            return Self.from_memory(error.memory.take())
        return Self(Variant[MemoryError, PubSubError, NoneType](error^))

    @staticmethod
    def from_prepared_delivery(var error: PreparedPubSubError) -> Self:
        if error.kind() == PreparedPubSubError.Memory:
            return Self.from_memory(error.memory_error().copy())
        return Self(
            Variant[MemoryError, PubSubError, NoneType](error.policy_error())
        )

    def code(self) -> Int:
        if self._arm.isa[MemoryError]():
            return Self.Memory
        if self._arm.isa[PubSubError]():
            return Self.Delivery
        return Self.RevisionExhausted

    def take_memory(deinit self) -> Optional[MemoryError]:
        if self._arm.isa[MemoryError]():
            return self._arm^.unwrap[MemoryError]()
        return None

    def take_delivery(deinit self) -> Optional[PubSubError]:
        if self._arm.isa[PubSubError]():
            return self._arm^.unwrap[PubSubError]()
        return None

    def write_to(self, mut writer: Some[Writer]):
        writer.write("invalidation error ", self.code())


@fieldwise_init
struct _Revision(Movable, UnsafeAuditedCapture):
    var key: InvalidationKey
    var revision: UInt64
    var next: Optional[SlotLease[Self]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        # The recursive edge retains precisely this fixed revision family.
        # No application payload or environment is erased by that edge.
        from ..core.capture import require_owned_capture

        require_owned_capture[InvalidationKey]()


struct _State(Movable, UnsafeAuditedCapture):
    var gate: BlockingSpinLock
    var next_revision: Optional[UInt64]
    var head: Optional[SlotLease[_Revision]]
    var count: Int
    var capacity: PreparedInvalidationCapacity
    var fixed: Optional[PreparedValues[_Revision]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        from ..core.capture import require_owned_capture

        require_owned_capture[InvalidationKey]()

    def __init__(
        out self,
        capacity: PreparedInvalidationCapacity,
        var fixed: Optional[PreparedValues[_Revision]] = None,
    ):
        self.gate = BlockingSpinLock()
        self.next_revision = UInt64(1)
        self.head = None
        self.count = 0
        self.capacity = capacity
        self.fixed = fixed^

    def __deinit__(deinit self):
        self.reset()
        _ = self.head^
        _ = self.fixed^

    def reset(mut self):
        var head: Optional[SlotLease[_Revision]] = None
        if self.head:
            head = self.head.take()
        while head:
            var current = head.take()
            head = current.value().next.take() if current.value().next else None
            _ = current^
        if self.fixed:
            while case .some(var entry) = self.fixed.value().pop():
                _ = entry^
        self.count = 0
        self.next_revision = UInt64(1)

    def _unsafe_find(
        self, key: InvalidationKey
    ) -> Optional[Pointer[_Revision, MutUnsafeUntrackedOrigin]]:
        if self.fixed:
            for index in range(len(self.fixed.value())):
                ref entry = self.fixed.value()._unsafe_at(index)
                if entry.key.equals(key):
                    return Pointer[_Revision, MutUnsafeUntrackedOrigin](
                        unsafe_from_address=Int(Pointer(to=entry))
                    )
            return None
        if not self.head:
            return None
        var current = Pointer[_Revision, MutUnsafeUntrackedOrigin](
            unsafe_from_address=Int(Pointer(to=self.head.value().value()))
        )
        while True:
            if current[].key.equals(key):
                return current
            if not current[].next:
                return None
            current = Pointer[_Revision, MutUnsafeUntrackedOrigin](
                unsafe_from_address=Int(
                    Pointer(to=current[].next.value().value())
                )
            )

    def prepend(mut self, var entry: SlotLease[_Revision]):
        entry.value().next = self.head^
        self.head = entry^
        self.count += 1


@fieldwise_init
struct _Update(Movable):
    var existing: Optional[Pointer[_Revision, MutUnsafeUntrackedOrigin]]
    var added: Optional[SlotLease[_Revision]]
    var fixed_added: Optional[_Revision]
    var next: Optional[SlotLease[Self]]


struct _RevisionGuard(Movable):
    var state: Pointer[_State, MutUnsafeUntrackedOrigin]
    var held: Bool
    var token: Int

    def __init__(out self, state: Pointer[_State, MutUnsafeUntrackedOrigin]):
        self.state = state
        self.held = True
        var marker = 0
        self.token = Int(Pointer(to=marker)) | 1
        state[].gate.lock(self.token)

    def release(mut self):
        if self.held:
            self.held = False
            _ = self.state[].gate.unlock(self.token)

    def __deinit__(deinit self):
        if self.held:
            _ = self.state[].gate.unlock(self.token)


struct _PendingKeys(Movable):
    var _arm: Variant[
        PoolLease[PreparedValues[InvalidationKey]],
        PreparedValues[InvalidationKey],
    ]

    @implicit
    def __init__(out self, var row: PoolLease[PreparedValues[InvalidationKey]]):
        self._arm = Variant[
            PoolLease[PreparedValues[InvalidationKey]],
            PreparedValues[InvalidationKey],
        ](row^)

    @implicit
    def __init__(out self, var values: PreparedValues[InvalidationKey]):
        self._arm = Variant[
            PoolLease[PreparedValues[InvalidationKey]],
            PreparedValues[InvalidationKey],
        ](values^)

    def capacity(self) -> Int:
        if self._arm.isa[PreparedValues[InvalidationKey]]():
            return self._arm[PreparedValues[InvalidationKey]].capacity()
        return (
            self._arm[PoolLease[PreparedValues[InvalidationKey]]]
            .value()
            .capacity()
        )

    def append(mut self, var key: InvalidationKey) raises MemoryError:
        if self._arm.isa[PreparedValues[InvalidationKey]]():
            self._arm[PreparedValues[InvalidationKey]].append(key^)
        else:
            self._arm[
                PoolLease[PreparedValues[InvalidationKey]]
            ].value().append(key^)

    def pop_front(mut self) -> Optional[InvalidationKey]:
        if self._arm.isa[PreparedValues[InvalidationKey]]():
            return self._arm[PreparedValues[InvalidationKey]].pop_front()
        return (
            self._arm[PoolLease[PreparedValues[InvalidationKey]]]
            .value()
            .pop_front()
        )

    def __deinit__(deinit self):
        if self._arm.isa[PoolLease[PreparedValues[InvalidationKey]]]():
            ref values = self._arm[
                PoolLease[PreparedValues[InvalidationKey]]
            ].value()
            while case .some(var key) = values.pop():
                _ = key^
        _ = self._arm^


struct _Commit[C: Movable & Deinitable, apply: def(C) thin -> NoneType](
    Movable
):
    var state: Pointer[_State, MutUnsafeUntrackedOrigin]
    var revision: UInt64
    var updates: Optional[SlotLease[_Update]]
    var capture: Self.C
    var installed: Bool
    var revision_gate: Optional[_RevisionGuard]
    var pending_keys: Optional[_PendingKeys]

    def __init__(
        out self,
        state: Pointer[_State, MutUnsafeUntrackedOrigin],
        revision: UInt64,
        var updates: Optional[SlotLease[_Update]],
        var capture: Self.C,
        var revision_gate: Optional[_RevisionGuard],
        var pending_keys: Optional[_PendingKeys] = None,
    ):
        self.state = state
        self.revision = revision
        self.updates = updates^
        self.capture = capture^
        self.installed = False
        self.revision_gate = revision_gate^
        self.pending_keys = pending_keys^

    def __deinit__(deinit self):
        if self.revision_gate:
            self.revision_gate.value().release()
        var head = self.updates^
        while head:
            var current = head.take()
            head = current.value().next.take() if current.value().next else None
            _ = current^
        _ = self.pending_keys^

    def release_for_wait(mut self):
        if self.revision_gate:
            self.revision_gate.value().release()
        self.revision_gate = None

    def install(mut self):
        # Both caller's revision gate and the hub gate are held. All records
        # are already admitted; application callbacks/destructors are forbidden.
        if not self.revision_gate:
            self.revision_gate = _RevisionGuard(self.state)
        if self.revision == UInt64.max:
            self.state[].next_revision = None
        else:
            self.state[].next_revision = self.revision + 1
        if self.updates:
            var current = Pointer[_Update, MutUnsafeUntrackedOrigin](
                unsafe_from_address=Int(
                    Pointer(to=self.updates.value().value())
                )
            )
            while True:
                if current[].existing:
                    current[].existing.value()[].revision = self.revision
                if current[].added:
                    self.state[].prepend(current[].added.take())
                if current[].fixed_added:
                    self.state[].fixed.value()._unsafe_append_reserved(
                        current[].fixed_added.take()
                    )
                    self.state[].count += 1
                if not current[].next:
                    break
                current = Pointer[_Update, MutUnsafeUntrackedOrigin](
                    unsafe_from_address=Int(
                        Pointer(to=current[].next.value().value())
                    )
                )
        if self.pending_keys:
            while case .some(var key) = self.pending_keys.value().pop_front():
                self.state[].fixed.value()._unsafe_append_reserved(
                    _Revision(key^, self.revision, None)
                )
                self.state[].count += 1
        Self.apply(self.capture)
        # A woken subscriber may snapshot revisions immediately.
        self.revision_gate.value().release()
        self.installed = True


def _install[
    C: Movable & Deinitable, apply: def(C) thin -> NoneType
](commit: Pointer[_Commit[C, apply], MutUnsafeUntrackedOrigin],):
    commit[].install()


def _nothing(unused: NoneType):
    pass


struct _BatchRows:
    pass


struct _BatchBytes:
    pass


struct _StateRows:
    pass


struct _IndexBytes:
    pass


struct _UpdateRows:
    pass


struct _StatePoolRows:
    pass


struct _StatePoolIndices:
    pass


@fieldwise_init
struct PreparedInvalidationStatePool(Movable, UnsafeAuditedCapture):
    """One reusable actual revision index and metadata gate per registry."""

    var _pool: SlotPool[_State]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass  # Fixed closed revision family, with owned keys.

    @staticmethod
    def prepare(
        plan: MemoryPlan, instances: Int, capacity: PreparedInvalidationCapacity
    ) raises MemoryError -> Self:
        if instances < 0 or capacity.keys < 0:
            raise MemoryError(MemoryError.InvalidRange)
        var rows = plan.partition(
            Partition[_StatePoolRows](instances, size_of[_State]())
        )
        var bytes = plan.partition(
            Partition[_StatePoolIndices](
                instances,
                max(1, _checked_mul(capacity.keys, size_of[_Revision]())),
            )
        )

        def initialize(
            index: Int,
        ) raises MemoryError {bytes, capacity} -> _State:
            return _State(
                capacity,
                PreparedValues[_Revision](bytes._memory, capacity.keys),
            )

        return Self(rows^.prepare_pool[_State](initialize))

    def checkout(self) raises MemoryError -> SharedSlot[_State]:
        return self._pool.try_checkout().share()

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._pool.try_clone())


def _physical_count(count: UInt) raises MemoryError -> Int:
    if count > UInt(Int.max):
        raise MemoryError(MemoryError.ArithmeticOverflow)
    return Int(count)


def _batch_region_bytes(count: Int, width: Int) raises MemoryError -> Int:
    var rows = PreparedMemory.storage_bytes(
        count, size_of[PreparedValues[InvalidationKey]]()
    )
    var bytes = PreparedMemory.storage_bytes(
        count, max(1, _checked_mul(width, size_of[InvalidationKey]()))
    )
    return _checked_add(rows, bytes)


def _batch_storage_bytes(count: Int, width: Int) raises MemoryError -> Int:
    var root = PreparedMemory.storage_bytes(0, 0)
    return _checked_add(root, _batch_region_bytes(count, width))


def _prepare_batches(
    memory: PreparedMemory, count: Int, width: Int
) raises MemoryError -> SlotPool[PreparedValues[InvalidationKey]]:
    if count <= 0:
        raise MemoryError(MemoryError.InvalidLayout)
    var plan = MemoryPlan(_batch_storage_bytes(count, width), backing=memory)
    return _prepare_batch_regions(plan, count, width)


def _prepare_batch_regions(
    plan: MemoryPlan, count: Int, width: Int
) raises MemoryError -> SlotPool[PreparedValues[InvalidationKey]]:
    var rows = plan.partition(
        Partition[_BatchRows](count, size_of[PreparedValues[InvalidationKey]]())
    )
    var bytes = plan.partition(
        Partition[_BatchBytes](
            count, max(1, _checked_mul(width, size_of[InvalidationKey]()))
        )
    )

    def initialize(
        index: Int,
    ) raises MemoryError {bytes, width} -> PreparedValues[InvalidationKey]:
        return PreparedValues[InvalidationKey](bytes._memory, width)

    return rows^.prepare_pool[PreparedValues[InvalidationKey]](initialize)


def prepare_invalidation_batches(
    plan: MemoryPlan, count: Int, width: Int
) raises MemoryError -> SlotPool[PreparedValues[InvalidationKey]]:
    if count < 0 or width < 0:
        raise MemoryError(MemoryError.InvalidRange)
    return _prepare_batch_regions(plan, count, width)


@fieldwise_init
struct PreparedInvalidationRegistry(Movable, UnsafeAuditedCapture):
    var _unsafe_state: SharedSlot[_State]
    var _unsafe_hub: PreparedPubSub[PreparedInvalidationBatch]
    var _unsafe_records: Optional[PreparedMemory]
    var _unsafe_batches: Optional[PreparedMemory]
    var _unsafe_operations: PreparedMemory
    var _unsafe_batch_pool: Optional[SlotPool[PreparedValues[InvalidationKey]]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __deinit__(deinit self):
        if case .some(var last) = self._unsafe_state^.into_last():
            last.value().reset()
            _ = last^
        _ = self._unsafe_hub^
        _ = self._unsafe_records^
        _ = self._unsafe_batches^
        _ = self._unsafe_operations^
        _ = self._unsafe_batch_pool^

    @staticmethod
    def from_parts(
        var hub: PreparedPubSub[PreparedInvalidationBatch],
        var state: SharedSlot[_State],
        var batches: SlotPool[PreparedValues[InvalidationKey]],
        operations: PreparedMemory,
    ) raises MemoryError -> Self:
        if not state.value().fixed:
            raise MemoryError(MemoryError.UnsupportedRunContract)
        return Self(state^, hub^, None, None, operations.try_clone(), batches^)

    @staticmethod
    def update_storage_bytes(
        publishers: Int, keys_per_batch: Int
    ) raises MemoryError -> Int:
        return PreparedMemory.storage_bytes(
            _checked_mul(publishers, keys_per_batch), size_of[_Update]()
        )

    @staticmethod
    def update_layout() -> MemoryLayout:
        return MemoryLayout.of[_Update]()

    @staticmethod
    def prepare(
        plan: MemoryPlan, capacity: PreparedInvalidationCapacity
    ) raises PreparedInvalidationError -> Self:
        """Prepare the full declared inventory in one caller-selected plan.

        `capacity.storage_bytes()` includes these region geometries; the shared
        plan's root control and caller-owned stable key pointees are separate.
        """
        _ = capacity.storage_bytes()
        var options = capacity.options()
        var delivery = capacity.delivery.value()
        var count: Int
        var publishers: Int
        try:
            count = _physical_count(delivery.payloads)
            publishers = _physical_count(delivery.publishers)
        except error:
            raise PreparedInvalidationError.from_memory(error^)
        var hub: PreparedPubSub[PreparedInvalidationBatch]
        try:
            hub = PreparedPubSub[PreparedInvalidationBatch].prepare(
                plan, options, delivery
            )
        except error:
            raise PreparedInvalidationError.from_prepared_delivery(error^)
        try:
            var control = plan.partition(
                Partition[_StateRows](1, size_of[_State]())
            )
            var records = plan.partition(
                Partition[_IndexBytes](
                    1, max(1, _checked_mul(capacity.keys, size_of[_Revision]()))
                )
            )
            var index = PreparedValues[_Revision](
                records._memory, capacity.keys
            )
            var batches = _prepare_batch_regions(
                plan, count, capacity.keys_per_batch
            )
            var operations = plan.partition(
                Partition[_UpdateRows](
                    _checked_mul(publishers, capacity.keys_per_batch),
                    size_of[_Update](),
                )
            )
            return Self(
                control._memory.reserve[_State]()
                .initialize(_State(capacity, index^))
                .share(),
                hub^,
                None,
                None,
                operations^._seal_backing(),
                batches^,
            )
        except error:
            raise PreparedInvalidationError.from_memory(error^)

    @staticmethod
    def prepare(
        control: PreparedMemory,
        records: PreparedMemory,
        batches: PreparedMemory,
        hub_memory: PreparedMemory,
        payloads: PreparedMemory,
        subscribers: PreparedMemory,
        links: PreparedMemory,
        operations: PreparedMemory,
        capacity: PreparedInvalidationCapacity,
        buffer: BoundedQueueCapacity,
        overflow: PubSubOverflow = PubSubOverflow.drop_oldest,
    ) raises PreparedInvalidationError -> Self:
        return Self._prepare(
            control,
            records,
            batches,
            hub_memory,
            payloads,
            subscribers,
            links,
            operations,
            capacity,
            buffer,
            overflow,
            True,
        )

    @staticmethod
    def prepare_ordinary(
        control: PreparedMemory,
        records: PreparedMemory,
        batches: PreparedMemory,
        hub_memory: PreparedMemory,
        payloads: PreparedMemory,
        subscribers: PreparedMemory,
        links: PreparedMemory,
        operations: PreparedMemory,
        capacity: PreparedInvalidationCapacity,
        buffer: BoundedQueueCapacity,
        overflow: PubSubOverflow = PubSubOverflow.drop_oldest,
    ) raises PreparedInvalidationError -> Self:
        """Keep ordinary indices and snapshots growing through selected R."""
        return Self._prepare(
            control,
            records,
            batches,
            hub_memory,
            payloads,
            subscribers,
            links,
            operations,
            capacity,
            buffer,
            overflow,
            False,
        )

    @staticmethod
    def _prepare(
        control: PreparedMemory,
        records: PreparedMemory,
        batches: PreparedMemory,
        hub_memory: PreparedMemory,
        payloads: PreparedMemory,
        subscribers: PreparedMemory,
        links: PreparedMemory,
        operations: PreparedMemory,
        capacity: PreparedInvalidationCapacity,
        buffer: BoundedQueueCapacity,
        overflow: PubSubOverflow,
        fixed: Bool,
    ) raises PreparedInvalidationError -> Self:
        if (
            capacity.keys <= 0
            or capacity.keys_per_batch <= 0
            or capacity.bytes_per_key < 0
            or (fixed and overflow.code == PubSubOverflow.backpressure.code)
        ):
            raise PreparedInvalidationError.from_memory(
                MemoryError(MemoryError.InvalidRange)
            )
        var hub: PreparedPubSub[PreparedInvalidationBatch]
        try:
            hub = PreparedPubSub[PreparedInvalidationBatch](
                hub_memory,
                payloads,
                subscribers,
                links,
                buffer,
                overflow,
                capacity.replay,
            )
        except error:
            raise PreparedInvalidationError.from_delivery(error^)
        try:
            var index: Optional[PreparedValues[_Revision]] = None
            var batch_pool: Optional[
                SlotPool[PreparedValues[InvalidationKey]]
            ] = None
            var record_memory: Optional[PreparedMemory] = None
            var batch_memory: Optional[PreparedMemory] = None
            if fixed:
                index = PreparedValues[_Revision](records, capacity.keys)
                batch_pool = _prepare_batches(
                    batches, payloads.usage().capacity, capacity.keys_per_batch
                )
            else:
                record_memory = records.try_clone()
                batch_memory = batches.try_clone()
            return Self(
                control.reserve[_State]()
                .initialize(_State(capacity, index^))
                .share(),
                hub^,
                record_memory^,
                batch_memory^,
                operations.try_clone(),
                batch_pool^,
            )
        except error:
            raise PreparedInvalidationError.from_memory(error^)

    def try_clone(self) raises MemoryError -> Self:
        var pool: Optional[SlotPool[PreparedValues[InvalidationKey]]] = None
        if self._unsafe_batch_pool:
            pool = self._unsafe_batch_pool.value().try_clone()
        var records: Optional[PreparedMemory] = None
        var batches: Optional[PreparedMemory] = None
        if self._unsafe_records:
            records = self._unsafe_records.value().try_clone()
        if self._unsafe_batches:
            batches = self._unsafe_batches.value().try_clone()
        return Self(
            self._unsafe_state.try_clone(),
            self._unsafe_hub.try_clone(),
            records^,
            batches^,
            self._unsafe_operations.try_clone(),
            pool^,
        )

    def start_ordered[
        C: Movable & Deinitable, apply: def(C) thin -> NoneType
    ](
        self,
        var batch: InvalidationKeys,
        var pending: PoolLease[PreparedValues[InvalidationKey]],
        var capture: C,
    ) raises MemoryError -> PendingInvalidation[C, apply]:
        require_owned_capture[C]()
        return PendingInvalidation[C, apply](
            self.try_clone(), batch^, _PendingKeys(pending^), None, capture^
        )

    def start_ordered_with_publication[
        C: Movable & Deinitable, apply: def(C) thin -> NoneType
    ](
        self,
        var batch: InvalidationKeys,
        var pending: PoolLease[PreparedValues[InvalidationKey]],
        var publication: PreparedPublication[PreparedInvalidationBatch],
        var capture: C,
    ) raises MemoryError -> PendingInvalidation[C, apply]:
        require_owned_capture[C]()
        if (
            publication._unsafe_hub._unsafe_header
            != self._unsafe_hub._unsafe_hub._unsafe_header
            or publication._unsafe_hub._unsafe_index
            != self._unsafe_hub._unsafe_hub._unsafe_index
        ):
            raise MemoryError(MemoryError.InvalidLayout)
        return PendingInvalidation[C, apply](
            self.try_clone(),
            batch^,
            _PendingKeys(pending^),
            publication^,
            capture^,
        )

    def start_ordered_ordinary[
        C: Movable & Deinitable, apply: def(C) thin -> NoneType
    ](
        self,
        var batch: InvalidationKeys,
        var pending: PreparedValues[InvalidationKey],
        var capture: C,
    ) raises MemoryError -> PendingInvalidation[C, apply]:
        require_owned_capture[C]()
        return PendingInvalidation[C, apply](
            self.try_clone(), batch^, _PendingKeys(pending^), None, capture^
        )

    def subscribe(
        self,
    ) raises PreparedInvalidationError -> PreparedSubscription[
        PreparedInvalidationBatch
    ]:
        try:
            return self._unsafe_hub.subscribe()
        except error:
            raise PreparedInvalidationError.from_delivery(error^)

    def revision_of(self, keys: InvalidationKeys) -> Optional[UInt64]:
        var state = self._unsafe_state._unsafe_mut_pointer()
        var result: Optional[UInt64] = None
        with BlockingScopedLock(state[].gate):
            for index in range(keys.size()):
                if case .some(entry) = state[]._unsafe_find(
                    keys._unsafe_key(index)
                ):
                    if not result or result.value() < entry[].revision:
                        result = entry[].revision
        return result

    def invalidate(
        self, keys: Span[mut=False, InvalidationKey, _]
    ) raises PreparedInvalidationError -> Optional[PublishReport]:
        return self._unsafe_publish_guarded[NoneType, _nothing](keys, None)

    def _unsafe_publish_guarded[
        C: Movable & Deinitable, apply: def(C) thin -> NoneType
    ](
        self,
        keys: Span[mut=False, InvalidationKey, _],
        var capture: C,
    ) raises PreparedInvalidationError -> Optional[PublishReport]:
        """Internal: trusted metadata commit cannot allocate or reenter either gate.
        """
        if len(keys) == 0:
            apply(capture)
            return None
        var state = self._unsafe_state._unsafe_mut_pointer()
        var selected: InvalidationKeys
        try:
            if self._unsafe_batch_pool:
                selected = InvalidationKeys.from_pool(
                    keys,
                    self._unsafe_batch_pool.value().try_checkout(),
                    state[].capacity.bytes_per_key,
                )
            else:
                if not self._unsafe_batches:
                    raise MemoryError(MemoryError.MissingRuntimeStorage)
                selected = InvalidationKeys.prepare(
                    keys,
                    self._unsafe_batches.value(),
                    state[].capacity.keys_per_batch,
                    state[].capacity.bytes_per_key,
                )
        except error:
            raise PreparedInvalidationError.from_memory(error^)
        var publication: PreparedPublication[PreparedInvalidationBatch]
        try:
            publication = self._unsafe_hub.admit_publication(
                self._unsafe_operations
            )
        except error:
            raise PreparedInvalidationError.from_delivery(error^)
        var commit = _stage_commit[C, apply](
            self, selected, capture^, None, True
        )
        var pending = publication^.start(
            PreparedInvalidationBatch(commit.revision, selected^)
        )
        var context = RunContext()
        var pointer = Pointer[_Commit[C, apply], MutUnsafeUntrackedOrigin](
            unsafe_from_address=Int(Pointer(to=commit))
        )
        var outcome = pending._unsafe_poll_with_commit[
            Pointer[_Commit[C, apply], MutUnsafeUntrackedOrigin],
            _install[C, apply],
        ](pointer, context)
        _ = commit.installed
        # Nonblocking overflow has no accepted pending publication here.
        if not outcome:
            raise PreparedInvalidationError.from_delivery(
                PubSubError(PubSubError.inconsistent_delivery, None)
            )
        try:
            return outcome.take().take()
        except error:
            raise PreparedInvalidationError.from_delivery(error^)

    def shutdown_now(self, mode: PubSubShutdown) -> Bool:
        return self._unsafe_hub.shutdown_now(mode)


def _stage_commit[
    C: Movable & Deinitable, apply: def(C) thin -> NoneType
](
    registry: PreparedInvalidationRegistry,
    keys: InvalidationKeys,
    var capture: C,
    var pending_keys: Optional[_PendingKeys],
    keep_locked: Bool,
) raises PreparedInvalidationError -> _Commit[C, apply]:
    var state = registry._unsafe_state._unsafe_mut_pointer()
    var revision_gate = _RevisionGuard(state)
    if not state[].next_revision:
        raise PreparedInvalidationError.revision_exhausted()
    var revision = state[].next_revision.value()
    var updates: Optional[SlotLease[_Update]] = None
    var missing = 0
    try:
        for index in range(keys.size()):
            ref key = keys._unsafe_key(index)
            var entry = state[]._unsafe_find(key)
            var added: Optional[SlotLease[_Revision]] = None
            var fixed_added: Optional[_Revision] = None
            if not entry:
                missing += 1
                if missing > state[].capacity.keys - state[].count:
                    raise MemoryError(
                        MemoryError.CollectionReservationFailed if keep_locked else MemoryError.NoSlot
                    )
                if pending_keys:
                    if missing > pending_keys.value().capacity():
                        raise MemoryError(MemoryError.NoSlot)
                    pending_keys.value().append(key.try_clone())
                    if state[].fixed:
                        continue
                if state[].fixed:
                    fixed_added = _Revision(key.try_clone(), revision, None)
                else:
                    if not registry._unsafe_records:
                        raise MemoryError(MemoryError.MissingRuntimeStorage)
                    var fresh = registry._unsafe_records.value().reserve[
                        _Revision
                    ]()
                    var retained: InvalidationKey
                    if pending_keys:
                        var staged = pending_keys.value().pop_front()
                        retained = staged.take()
                    else:
                        retained = key.try_clone()
                    added = fresh^.initialize(
                        _Revision(retained^, revision, None)
                    )
            var node = registry._unsafe_operations.reserve[_Update]()
            updates = node^.initialize(
                _Update(entry, added^, fixed_added^, updates^)
            )
    except error:
        var rollback = _Commit[C, apply](
            state, revision, updates^, capture^, revision_gate^, pending_keys^
        )
        _ = rollback^
        raise PreparedInvalidationError.from_memory(error^)
    # Ordinary native publication reserves a generation before delivery. Stored
    # indices commit it atomically with their prepared publication instead.
    if not keep_locked and not state[].fixed:
        if revision == UInt64.max:
            state[].next_revision = None
        else:
            state[].next_revision = revision + 1
    var commit = _Commit[C, apply](
        state, revision, updates^, capture^, revision_gate^, pending_keys^
    )
    if not keep_locked:
        commit.release_for_wait()
    return commit^


struct PendingInvalidation[
    C: Movable & Deinitable, apply: def(C) thin -> NoneType
](PendingOperation, UnsafeAuditedCapture):
    """One ordered transaction: no revision gate remains held while suspended.

    The caller owns the registry's ordering permit through this operation. All
    missing keys are staged in its real pending vector; commit moves them into
    the already admitted fixed index. Publication retirement precedes permit
    retirement in the enclosing ordinary invalidation operation.
    """

    comptime A = Optional[PublishReport]
    comptime E = PreparedInvalidationError
    var registry: PreparedInvalidationRegistry
    var batch: Optional[InvalidationKeys]
    var pending_keys: Optional[_PendingKeys]
    var publication: Optional[PreparedPublication[PreparedInvalidationBatch]]
    var capture: Optional[Self.C]
    var commit: Optional[_Commit[Self.C, Self.apply]]
    var publishing: Optional[PreparedPublish[PreparedInvalidationBatch]]
    var done: Bool
    var interrupted: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        # The registry owns the exact _State named by the private commit pointer.
        # All recursive revision/update nodes carry only canonical owned keys.
        require_owned_capture[Self.C]()
        require_owned_capture[InvalidationKeys]()
        require_owned_capture[PreparedInvalidationRegistry]()

    def __init__(
        out self,
        var registry: PreparedInvalidationRegistry,
        var batch: InvalidationKeys,
        var pending: _PendingKeys,
        var publication: Optional[
            PreparedPublication[PreparedInvalidationBatch]
        ],
        var capture: Self.C,
    ):
        self.registry = registry^
        self.batch = batch^
        self.pending_keys = pending^
        self.publication = publication^
        self.capture = capture^
        self.commit = None
        self.publishing = None
        self.done = False
        self.interrupted = False

    def retire(mut self):
        self.publishing = None
        self.publication = None
        self.commit = None
        self.pending_keys = None
        self.batch = None
        self.capture = None

    def __deinit__(deinit self):
        self.retire()
        _ = self.registry^

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        if self.done:
            return None
        if not self.publishing:
            if context.interrupted() or self.interrupted:
                self.done = True
                self.retire()
                return Outcome[Self.A, Self.E].failure(self.cancelled())
            if self.batch.value().size() == 0:
                Self.apply(self.capture.value())
                self.done = True
                self.retire()
                return Outcome[Self.A, Self.E].success(None)
            try:
                # Stored mode admits publication before index staging. Native
                # ordinary mode reserves its revision before admission, as Rust.
                if (
                    not self.publication
                    and self.registry._unsafe_state.value().fixed
                ):
                    self.publication = (
                        self.registry._unsafe_hub.admit_publication(
                            self.registry._unsafe_operations
                        )
                    )
            except error:
                self.done = True
                self.retire()
                return Outcome[Self.A, Self.E].failure(
                    Self.E.from_delivery(error^)
                )
            try:
                self.commit = _stage_commit[Self.C, Self.apply](
                    self.registry,
                    self.batch.value(),
                    self.capture.take(),
                    self.pending_keys.take(),
                    False,
                )
            except error:
                self.done = True
                self.retire()
                return Outcome[Self.A, Self.E].failure(error^)
            if not self.publication:
                try:
                    self.publication = (
                        self.registry._unsafe_hub.admit_publication(
                            self.registry._unsafe_operations
                        )
                    )
                except error:
                    self.done = True
                    self.retire()
                    return Outcome[Self.A, Self.E].failure(
                        Self.E.from_delivery(error^)
                    )
            self.publishing = self.publication.take().start(
                PreparedInvalidationBatch(
                    self.commit.value().revision, self.batch.take()
                )
            )
        var pointer = Pointer[_Commit[Self.C, Self.apply], MutUnsafeUntrackedOrigin](
            unsafe_from_address=Int(Pointer(to=self.commit.value()))
        )
        var outcome = self.publishing.value()._unsafe_poll_with_commit[
            Pointer[_Commit[Self.C, Self.apply], MutUnsafeUntrackedOrigin],
            _install[Self.C, Self.apply],
        ](pointer, context)
        if not outcome:
            return None
        self.done = True
        try:
            var report = outcome.take().take()
            self.retire()
            return Outcome[Self.A, Self.E].success(report)
        except error:
            self.retire()
            return Outcome[Self.A, Self.E].failure(Self.E.from_delivery(error^))

    def request_interrupt(mut self):
        self.interrupted = True
        if self.publishing:
            self.publishing.value().request_interrupt()

    def cancelled(self) -> Self.E:
        return Self.E.from_delivery(PubSubError(PubSubError.interrupted, None))

    def driver_lost(self) -> Self.E:
        return Self.E.from_delivery(PubSubError(PubSubError.driver_lost, None))

    def settle_driver_loss(mut self) -> Self.E:
        if self.publishing:
            var error = self.publishing.value().settle_driver_loss()
            self.done = True
            self.retire()
            return Self.E.from_delivery(error^)
        self.done = True
        self.retire()
        return self.driver_lost()
