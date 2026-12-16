"""Cold keyed semaphore recipes over an application-provisioned bounded index.

Ordinary and prepared callers share one engine. ``make`` obtains a fresh engine
through its typed R provision callback at execution; ``from_prepared`` retains
an existing index. Construction storage owns all deferred recipe captures.
"""
from std.utils.lock import BlockingSpinLock, BlockingScopedLock
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..core.computation import Effect, HasMemory
from ..core.outcome import Outcome
from ..memory.storage import PreparedMemory, SharedSlot, MemoryError
from .semaphore import (
    PositiveWeight,
    SemaphoreError,
    SemaphorePermit,
    _AcquireEffect,
    _acquire_failure,
    _memory_error,
)
from .partitioned_semaphore import PreparedPartitionedSemaphore


struct _KeyCell[K: Movable & Deinitable](Movable):
    var gate: BlockingSpinLock
    var key: Optional[Self.K]

    def __init__(out self, var key: Self.K):
        self.gate = BlockingSpinLock()
        self.key = key^


struct PartitionedSemaphore[
    K: Movable & Deinitable, less: def(K, K) thin -> Bool
](Movable, UnsafeAuditedCapture):
    """Independent FIFO admission per key with explicit application storage."""

    var _engine: PreparedPartitionedSemaphore[Self.K, Self.less]

    @staticmethod
    @inline(.always)
    def audit_capture():
        PreparedPartitionedSemaphore[Self.K, Self.less].audit_capture()

    def __init__(
        out self,
        *,
        var unsafe_engine: PreparedPartitionedSemaphore[Self.K, Self.less],
    ):
        self._engine = unsafe_engine^

    @staticmethod
    def from_prepared(
        engine: PreparedPartitionedSemaphore[Self.K, Self.less]
    ) raises MemoryError -> Self:
        """Retain the existing prepared index and its independent waiter pools.
        """
        return Self(unsafe_engine=engine.try_clone())

    @staticmethod
    def new(
        memory: PreparedMemory, capacity: PositiveWeight
    ) raises MemoryError -> Self:
        """Grow ordinary partitions from the application's allocation authority.

        This mode has no separate partition quota. New keys, semaphore state,
        waiters and paired index buffers use the supplied memory and report
        actual physical refusal. Prepared callers keep their fixed inventory.
        """
        return Self(
            unsafe_engine=PreparedPartitionedSemaphore[Self.K, Self.less].new(
                memory, capacity
            )
        )

    def try_clone(self) raises MemoryError -> Self:
        return Self(unsafe_engine=self._engine.try_clone())

    def capacity(self) -> Int:
        return self._engine.capacity()

    @staticmethod
    def make[
        R: HasMemory,
        provision: def(PositiveWeight, mut R) thin -> Outcome[
            PreparedPartitionedSemaphore[Self.K, Self.less], SemaphoreError
        ] = _default_provision[Self.K, Self.less, R],
    ](capacity: PositiveWeight, mut construction: PreparedMemory) -> Effect[
        Self, SemaphoreError, R
    ]:
        """Provision a fresh index lazily through the executing environment.

        The default grows through R.memory(). An explicit provision callback
        can select prepared state, index, and semaphore pools instead. Its
        original typed provisioning failure is returned unchanged.
        """
        return Effect[Self, SemaphoreError, R].leaf[
            PositiveWeight,
            _make[Self.K, Self.less, R, provision],
            _memory_error,
        ](capacity, construction)

    def acquire_with[
        R: HasMemory, key: def(mut R) thin -> Outcome[Self.K, SemaphoreError]
    ](self, count: PositiveWeight, mut construction: PreparedMemory) -> Effect[
        SemaphorePermit, SemaphoreError, R
    ]:
        """Create one fresh owned key through R on each started valid request.
        """
        try:
            var request = _Request[Self.K, Self.less](self.try_clone(), count)
            return Effect[SemaphorePermit, SemaphoreError, R].pending_bounded[
                _Request[Self.K, Self.less],
                _AcquireEffect,
                0,
                _acquire_with[Self.K, Self.less, R, key],
                _memory_error,
            ](request^, construction)
        except error:
            return Effect[SemaphorePermit, SemaphoreError, R].refused(
                error^, _memory_error
            )

    def acquire[
        R: HasMemory
    ](
        self,
        var key: Self.K,
        count: PositiveWeight,
        mut construction: PreparedMemory,
    ) -> Effect[SemaphorePermit, SemaphoreError, R]:
        """Move a key into the first started valid request; retries report consumed.

        The shared cell is physically admitted before the recipe is published.
        Exceeding the weight limit never takes its key, including on retries.
        """
        require_owned_capture[Self.K]()
        try:
            var retained = self.try_clone()
            var cell = (
                construction.reserve[_KeyCell[Self.K]]()
                .initialize(_KeyCell[Self.K](key^))
                .share()
            )
            var request = _OnceRequest[Self.K, Self.less](
                retained^, count, cell^
            )
            return Effect[SemaphorePermit, SemaphoreError, R].pending_bounded[
                _OnceRequest[Self.K, Self.less],
                _AcquireEffect,
                0,
                _acquire_once[Self.K, Self.less, R],
                _memory_error,
            ](request^, construction)
        except error:
            return Effect[SemaphorePermit, SemaphoreError, R].refused(
                error^, _memory_error
            )

    def prune_idle[
        R: HasMemory
    ](self, mut construction: PreparedMemory) -> Effect[Int, SemaphoreError, R]:
        try:
            return Effect[Int, SemaphoreError, R].leaf[
                Self, _prune[Self.K, Self.less, R], _memory_error
            ](self.try_clone(), construction)
        except error:
            return Effect[Int, SemaphoreError, R].refused(error^, _memory_error)

    def close[
        R: HasMemory
    ](self, mut construction: PreparedMemory) -> Effect[
        Bool, SemaphoreError, R
    ]:
        try:
            return Effect[Bool, SemaphoreError, R].leaf[
                Self, _close[Self.K, Self.less, R], _memory_error
            ](self.try_clone(), construction)
        except error:
            return Effect[Bool, SemaphoreError, R].refused(
                error^, _memory_error
            )


@fieldwise_init
struct _Request[K: Movable & Deinitable, less: def(K, K) thin -> Bool](Movable):
    var selected: PartitionedSemaphore[Self.K, Self.less]
    var count: PositiveWeight


@fieldwise_init
struct _OnceRequest[K: Movable & Deinitable, less: def(K, K) thin -> Bool](
    Movable, UnsafeAuditedCapture
):
    var selected: PartitionedSemaphore[Self.K, Self.less]
    var count: PositiveWeight
    var cell: SharedSlot[_KeyCell[Self.K]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        PartitionedSemaphore[Self.K, Self.less].audit_capture()
        require_owned_capture[Self.K]()
        # Shared cell owns the key; all mutable access is serialized by its gate.


def _default_provision[
    K: Movable & Deinitable, less: def(K, K) thin -> Bool, R: HasMemory
](capacity: PositiveWeight, mut environment: R) -> Outcome[
    PreparedPartitionedSemaphore[K, less], SemaphoreError
]:
    try:
        return Outcome[
            PreparedPartitionedSemaphore[K, less], SemaphoreError
        ].success(
            PreparedPartitionedSemaphore[K, less].new(
                environment.memory(), capacity
            )
        )
    except error:
        return Outcome[
            PreparedPartitionedSemaphore[K, less], SemaphoreError
        ].failure(_memory_error(error))


def _make[
    K: Movable & Deinitable,
    less: def(K, K) thin -> Bool,
    R: HasMemory,
    provision: def(PositiveWeight, mut R) thin -> Outcome[
        PreparedPartitionedSemaphore[K, less], SemaphoreError
    ],
](capacity: PositiveWeight, mut environment: R) -> Outcome[
    PartitionedSemaphore[K, less], SemaphoreError
]:
    var result = provision(capacity, environment)
    try:
        return Outcome[PartitionedSemaphore[K, less], SemaphoreError].success(
            PartitionedSemaphore[K, less](unsafe_engine=result^.take())
        )
    except error:
        return Outcome[PartitionedSemaphore[K, less], SemaphoreError].failure(
            error^
        )


def _partition[
    K: Movable & Deinitable, less: def(K, K) thin -> Bool
](
    selected: PartitionedSemaphore[K, less], var key: K, count: PositiveWeight
) -> _AcquireEffect:
    var result = selected._engine.partition(key^)
    try:
        var semaphore = result^.take()
        try:
            return semaphore._engine.acquire(count).with_context()
        except error:
            return _AcquireEffect(_acquire_failure(error^))
    except refusal:
        return _AcquireEffect(_acquire_failure(refusal.error.copy()))


def _acquire_with[
    K: Movable & Deinitable,
    less: def(K, K) thin -> Bool,
    R: HasMemory,
    key: def(mut R) thin -> Outcome[K, SemaphoreError],
](request: _Request[K, less], mut environment: R) -> _AcquireEffect:
    if request.count.value() > request.selected.capacity():
        return _AcquireEffect(
            _acquire_failure(
                SemaphoreError(SemaphoreError.exceeds_capacity, None)
            )
        )
    var candidate = key(environment)
    try:
        return _partition[K, less](
            request.selected, candidate^.take(), request.count
        )
    except error:
        return _AcquireEffect(_acquire_failure(error^))


def _acquire_once[
    K: Movable & Deinitable, less: def(K, K) thin -> Bool, R: HasMemory
](request: _OnceRequest[K, less], mut environment: R) -> _AcquireEffect:
    if request.count.value() > request.selected.capacity():
        return _AcquireEffect(
            _acquire_failure(
                SemaphoreError(SemaphoreError.exceeds_capacity, None)
            )
        )
    var cell = request.cell._unsafe_mut_pointer()
    var candidate: K
    with BlockingScopedLock(cell[].gate):
        if not cell[].key:
            return _AcquireEffect(
                _acquire_failure(
                    SemaphoreError(SemaphoreError.partition_key_consumed, None)
                )
            )
        candidate = cell[].key.take()
    var result = _partition[K, less](
        request.selected, candidate^, request.count
    )
    _ = request.cell
    return result^


def _prune[
    K: Movable & Deinitable, less: def(K, K) thin -> Bool, R: HasMemory
](selected: PartitionedSemaphore[K, less], mut environment: R) -> Outcome[
    Int, SemaphoreError
]:
    try:
        return Outcome[Int, SemaphoreError].success(
            selected._engine.prune_idle_now()
        )
    except error:
        return Outcome[Int, SemaphoreError].failure(_memory_error(error))


def _close[
    K: Movable & Deinitable, less: def(K, K) thin -> Bool, R: HasMemory
](selected: PartitionedSemaphore[K, less], mut environment: R) -> Outcome[
    Bool, SemaphoreError
]:
    try:
        return Outcome[Bool, SemaphoreError].success(
            selected._engine.close_now()
        )
    except error:
        return Outcome[Bool, SemaphoreError].failure(_memory_error(error))
