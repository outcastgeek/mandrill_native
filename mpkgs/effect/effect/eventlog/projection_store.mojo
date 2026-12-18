"""Atomic owning projection state/checkpoint publication; folds run elsewhere."""
from .types import ProjectionId, JournalStream, JournalCursor
from ..memory.storage import (
    PreparedMemory,
    SharedSlot,
    MemoryError,
    _checked_add,
)
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from std.utils import Variant
from std.utils.lock import BlockingSpinLock
from ..memory.buffer import PreparedValues
from ..core.outcome import Outcome, FailureReason, Defect, Refusal
from ..core.computation import Effect, HasMemory
from ..runtime.poll import PendingOperation, RunContext
from std.builtin.rebind import rebind_var


@fieldwise_init
struct ProjectionAccessError(ImplicitlyCopyable):
    pass


@fieldwise_init
struct _Capacity(ImplicitlyCopyable):
    pass


@fieldwise_init
struct _Consumed(ImplicitlyCopyable):
    pass


@fieldwise_init
struct _Duplicate(ImplicitlyCopyable):
    pass


@fieldwise_init
struct _KeyMismatch(ImplicitlyCopyable):
    pass


@fieldwise_init
struct _Regression(ImplicitlyCopyable):
    pass


@fieldwise_init
struct _InvalidVersion(ImplicitlyCopyable):
    pass


struct ProjectionStoreError(Copyable, Movable):
    comptime Capacity = 1
    comptime InputConsumed = 2
    comptime DuplicateSnapshot = 3
    comptime KeyMismatch = 4
    comptime CheckpointRegression = 5
    comptime InvalidVersion = 6
    comptime MemoryRefused = 7
    comptime Arm = Variant[
        _Capacity,
        _Consumed,
        _Duplicate,
        _KeyMismatch,
        _Regression,
        _InvalidVersion,
        MemoryError,
    ]
    var _arm: Self.Arm

    def __init__(out self, var arm: Self.Arm):
        self._arm = arm^

    @staticmethod
    def capacity() -> Self:
        return Self(_Capacity())

    @staticmethod
    def input_consumed() -> Self:
        return Self(_Consumed())

    @staticmethod
    def duplicate_snapshot() -> Self:
        return Self(_Duplicate())

    @staticmethod
    def key_mismatch() -> Self:
        return Self(_KeyMismatch())

    @staticmethod
    def checkpoint_regression() -> Self:
        return Self(_Regression())

    @staticmethod
    def invalid_version() -> Self:
        return Self(_InvalidVersion())

    @staticmethod
    def memory(error: MemoryError) -> Self:
        return Self(error.copy())

    def memory_failure(self) -> Optional[MemoryError]:
        if self._arm.isa[MemoryError]():
            return self._arm[MemoryError].copy()
        return None

    def code(self) -> Int:
        if self._arm.isa[_Capacity]():
            return Self.Capacity
        if self._arm.isa[_Consumed]():
            return Self.InputConsumed
        if self._arm.isa[_Duplicate]():
            return Self.DuplicateSnapshot
        if self._arm.isa[_KeyMismatch]():
            return Self.KeyMismatch
        if self._arm.isa[_Regression]():
            return Self.CheckpointRegression
        if self._arm.isa[_InvalidVersion]():
            return Self.InvalidVersion
        return Self.MemoryRefused


struct ProjectionVersion(Equatable, ImplicitlyCopyable, Movable):
    var _value: UInt32

    def __init__(out self, value: UInt32) raises ProjectionStoreError:
        if value == 0:
            raise ProjectionStoreError.invalid_version()
        self._value = value

    def value(self) -> UInt32:
        return self._value

    def __eq__(self, other: Self) -> Bool:
        return self._value == other._value


@fieldwise_init
struct ProjectionKey(Movable):
    var id: ProjectionId
    var stream: JournalStream

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.id.try_clone(), self.stream.try_clone())

    def equals(self, other: Self) -> Bool:
        return self.id == other.id and self.stream.equals(other.stream)


@fieldwise_init
struct ProjectionSnapshot[S: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var key: ProjectionKey
    var version: ProjectionVersion
    var checkpoint: JournalCursor
    var state: SharedSlot[Self.S]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[ProjectionKey]()
        require_owned_capture[Self.S]()

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.key.try_clone(),
            self.version,
            self.checkpoint,
            self.state.try_clone(),
        )


@fieldwise_init
struct _Committed[S: Movable & Deinitable](Movable):
    var snapshot: ProjectionSnapshot[Self.S]

    def take(deinit self) -> ProjectionSnapshot[Self.S]:
        return self.snapshot^


@fieldwise_init
struct _Conflict[S: Movable & Deinitable](Movable):
    var snapshot: Optional[ProjectionSnapshot[Self.S]]

    def take(deinit self) -> Optional[ProjectionSnapshot[Self.S]]:
        return self.snapshot^


@fieldwise_init
struct _VersionConflict(ImplicitlyCopyable):
    var version: ProjectionVersion


struct ProjectionWrite[S: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    comptime Committed = 1
    comptime Conflict = 2
    comptime VersionConflict = 3
    comptime Arm = Variant[
        _Committed[Self.S], _Conflict[Self.S], _VersionConflict
    ]
    var _arm: Self.Arm

    def __init__(out self, var arm: Self.Arm):
        self._arm = arm^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[ProjectionSnapshot[Self.S]]()

    @staticmethod
    def committed(var snapshot: ProjectionSnapshot[Self.S]) -> Self:
        return Self(_Committed[Self.S](snapshot^))

    @staticmethod
    def conflict(var snapshot: Optional[ProjectionSnapshot[Self.S]]) -> Self:
        return Self(_Conflict[Self.S](snapshot^))

    @staticmethod
    def version_conflict(version: ProjectionVersion) -> Self:
        return Self(_VersionConflict(version))

    def kind(self) -> Int:
        if self._arm.isa[_Committed[Self.S]]():
            return Self.Committed
        if self._arm.isa[_Conflict[Self.S]]():
            return Self.Conflict
        return Self.VersionConflict

    def committed_snapshot(
        self,
    ) raises ProjectionAccessError -> ref[
        self._arm[_Committed[Self.S]].snapshot
    ] ProjectionSnapshot[Self.S]:
        if self.kind() != Self.Committed:
            raise ProjectionAccessError()
        return self._arm[_Committed[Self.S]].snapshot

    def conflict_snapshot(
        self,
    ) raises ProjectionAccessError -> ref[
        self._arm[_Conflict[Self.S]].snapshot
    ] Optional[ProjectionSnapshot[Self.S]]:
        if self.kind() != Self.Conflict:
            raise ProjectionAccessError()
        return self._arm[_Conflict[Self.S]].snapshot

    def version(self) -> Optional[ProjectionVersion]:
        if self._arm.isa[_VersionConflict]():
            return self._arm[_VersionConflict].version
        return None

    def take_snapshot(deinit self) -> Optional[ProjectionSnapshot[Self.S]]:
        if self._arm.isa[_Committed[Self.S]]():
            return self._arm^.unwrap[_Committed[Self.S]]().take()
        if self._arm.isa[_Conflict[Self.S]]():
            return self._arm^.unwrap[_Conflict[Self.S]]().take()
        return None


struct ProjectionRequest[S: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    comptime Load = 1
    comptime CompareExchange = 2
    var kind: Int
    var key: ProjectionKey
    var expected: Optional[JournalCursor]
    var next: Optional[ProjectionSnapshot[Self.S]]

    def __init__(
        out self,
        kind: Int,
        var key: ProjectionKey,
        expected: Optional[JournalCursor] = None,
        var next: Optional[ProjectionSnapshot[Self.S]] = None,
    ):
        self.kind = kind
        self.key = key^
        self.expected = expected
        self.next = next^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[ProjectionSnapshot[Self.S]]()


struct ProjectionResponse[S: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var kind: Int
    var snapshot: Optional[ProjectionSnapshot[Self.S]]
    var written: Optional[ProjectionWrite[Self.S]]

    def __init__(
        out self,
        kind: Int,
        var snapshot: Optional[ProjectionSnapshot[Self.S]] = None,
        var written: Optional[ProjectionWrite[Self.S]] = None,
    ):
        self.kind = kind
        self.snapshot = snapshot^
        self.written = written^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[ProjectionSnapshot[Self.S]]()


trait AtomicProjectionStore(Movable):
    comptime State: Movable & Deinitable
    comptime Error: Movable & Deinitable
    comptime Operation: PendingOperation

    def start(
        self, var request: ProjectionRequest[Self.State]
    ) raises MemoryError -> Self.Operation:
        ...


trait HasProjectionStore(Movable):
    comptime ProjectionStore: AtomicProjectionStore

    def projection_store(ref self) -> ref[self] Self.ProjectionStore:
        ...


from .projection_table import _ProjectionTable


struct _ProjectionState[S: Movable & Deinitable, capacity: Int](
    Movable, UnsafeAuditedCapture
):
    var lock: BlockingSpinLock
    var snapshots: _ProjectionTable[ProjectionSnapshot[Self.S], Self.capacity]

    def __init__(out self):
        self.lock = BlockingSpinLock()
        self.snapshots = _ProjectionTable[
            ProjectionSnapshot[Self.S], Self.capacity
        ]()

    def __init__(
        out self, memory: PreparedMemory, limit: Int
    ) raises MemoryError:
        self.lock = BlockingSpinLock()
        self.snapshots = _ProjectionTable[
            ProjectionSnapshot[Self.S], Self.capacity
        ](memory, limit)

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[ProjectionSnapshot[Self.S]]()


struct _ProjectionGate[
    S: Movable & Deinitable, capacity: Int, origin: ImmOrigin
](Movable):
    var state: Pointer[
        _ProjectionState[Self.S, Self.capacity], MutUnsafeUntrackedOrigin
    ]
    var owner: ImmPointer[
        SharedSlot[_ProjectionState[Self.S, Self.capacity]], Self.origin
    ]
    var token: Int

    def __init__(
        out self,
        owner: ImmPointer[
            SharedSlot[_ProjectionState[Self.S, Self.capacity]], Self.origin
        ],
    ):
        self.owner = owner
        self.state = owner[]._unsafe_mut_pointer()
        var marker = 0
        self.token = Int(Pointer(to=marker)) | 1
        self.state[].lock.lock(self.token)

    def __deinit__(deinit self):
        _ = self.state[].lock.unlock(self.token)
        _ = self.owner[]._unsafe_index


def _find[
    S: Movable & Deinitable, capacity: Int
](state: _ProjectionState[S, capacity], key: ProjectionKey) -> Int:
    for index in range(len(state.snapshots)):
        if case .some(snapshot) = state.snapshots.get(index):
            if snapshot.key.equals(key):
                return index
    return -1


struct MemoryProjectionStore[S: Movable & Deinitable, capacity: Int = -1](
    AtomicProjectionStore, UnsafeAuditedCapture
):
    """Process-local store. A snapshot owns S without copying or invoking it."""

    comptime State = Self.S
    comptime Error = ProjectionStoreError
    comptime Operation = MemoryProjectionOperation[Self.S, Self.capacity]
    var _state: SharedSlot[_ProjectionState[Self.S, Self.capacity]]

    def start(
        self, var request: ProjectionRequest[Self.S]
    ) raises MemoryError -> Self.Operation:
        return Self.Operation(self.try_clone(), request^)

    def __init__(
        out self, var state: SharedSlot[_ProjectionState[Self.S, Self.capacity]]
    ):
        self._state = state^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[ProjectionSnapshot[Self.S]]()

    @staticmethod
    def prepare(memory: PreparedMemory) raises MemoryError -> Self:
        require_owned_capture[Self.S]()
        return Self(
            memory.reserve[_ProjectionState[Self.S, Self.capacity]]()
            .initialize(_ProjectionState[Self.S, Self.capacity]())
            .share()
        )

    @staticmethod
    def new(limit: Int, memory: PreparedMemory) raises MemoryError -> Self:
        require_owned_capture[Self.S]()
        var state = _ProjectionState[Self.S, Self.capacity](memory, limit)
        return Self(
            memory.reserve[_ProjectionState[Self.S, Self.capacity]]()
            .initialize(state^)
            .share()
        )

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._state.try_clone())

    def load(
        self, key: ProjectionKey
    ) raises MemoryError -> Optional[ProjectionSnapshot[Self.S]]:
        var gate = _ProjectionGate(Pointer(to=self._state))
        var index = _find(gate.state[], key)
        if index < 0:
            return None
        return gate.state[].snapshots.get(index).value().try_clone()

    @staticmethod
    def restore(
        memory: PreparedMemory,
        snapshots: Span[mut=False, ProjectionSnapshot[Self.S], _],
    ) raises ProjectionStoreError -> Self:
        var store: Self
        try:
            store = Self.prepare(memory)
        except error:
            raise ProjectionStoreError.memory(error)
        for index in range(len(snapshots)):
            var proposed: ProjectionSnapshot[Self.S]
            try:
                proposed = snapshots[index].try_clone()
            except error:
                raise ProjectionStoreError.memory(error)
            var result = store.compare_exchange(
                snapshots[index].key, None, proposed^
            )
            if result.kind() != ProjectionWrite[Self.S].Committed:
                raise ProjectionStoreError.duplicate_snapshot()
        return store^

    def snapshots(
        self, output: PreparedMemory
    ) raises MemoryError -> PreparedValues[ProjectionSnapshot[Self.S]]:
        var gate = _ProjectionGate(Pointer(to=self._state))
        var count = 0
        for index in range(len(gate.state[].snapshots)):
            count += Int(Bool(gate.state[].snapshots.get(index)))
        var result = PreparedValues[ProjectionSnapshot[Self.S]](output, count)
        var previous = -1
        for _ in range(count):
            var selected = -1
            for index in range(len(gate.state[].snapshots)):
                if not gate.state[].snapshots.get(index):
                    continue
                ref candidate = gate.state[].snapshots.get(index).value()
                if previous >= 0 and not _key_less(
                    gate.state[].snapshots.get(previous).value().key,
                    candidate.key,
                ):
                    continue
                if selected < 0 or _key_less(
                    candidate.key,
                    gate.state[].snapshots.get(selected).value().key,
                ):
                    selected = index
            result.append(
                gate.state[].snapshots.get(selected).value().try_clone()
            )
            previous = selected
        return result^

    def compare_exchange(
        self,
        key: ProjectionKey,
        expected: Optional[JournalCursor],
        var next: ProjectionSnapshot[Self.S],
    ) raises ProjectionStoreError -> ProjectionWrite[Self.S]:
        return self._compare_exchange(key, expected, next^, None)

    def _compare_exchange(
        self,
        key: ProjectionKey,
        expected: Optional[JournalCursor],
        var next: ProjectionSnapshot[Self.S],
        identity_limit: Optional[Int],
    ) raises ProjectionStoreError -> ProjectionWrite[Self.S]:
        if not next.key.equals(key):
            raise ProjectionStoreError.key_mismatch()
        var stored_key, version, checkpoint, state = next^.into_parts()
        return self._compare_exchange_parts(
            stored_key^, version, checkpoint, state^, expected, identity_limit
        )

    def _compare_exchange_parts(
        self,
        var key: ProjectionKey,
        version: ProjectionVersion,
        checkpoint: JournalCursor,
        var state: SharedSlot[Self.S],
        expected: Optional[JournalCursor],
        identity_limit: Optional[Int],
    ) raises ProjectionStoreError -> ProjectionWrite[Self.S]:
        var gate = _ProjectionGate(Pointer(to=self._state))
        var index = _find(gate.state[], key)
        if index >= 0:
            ref prior = gate.state[].snapshots.get(index).value()
            if prior.version != version:
                return ProjectionWrite[Self.S].version_conflict(prior.version)
        var matches = index < 0 and not expected
        if index >= 0 and expected:
            matches = (
                gate.state[].snapshots.get(index).value().checkpoint
                == expected.value()
            )
        if not matches:
            var current: Optional[ProjectionSnapshot[Self.S]] = None
            if index >= 0:
                try:
                    current = (
                        gate.state[].snapshots.get(index).value().try_clone()
                    )
                except error:
                    raise ProjectionStoreError.memory(error)
            return ProjectionWrite[Self.S].conflict(current^)
        var growing = False
        if index < 0:
            index = gate.state[].snapshots.vacant()
            if index < 0:
                if len(gate.state[].snapshots) >= gate.state[].snapshots.limit:
                    raise ProjectionStoreError.capacity()
                index = len(gate.state[].snapshots)
                growing = True
            if identity_limit:
                try:
                    var required = _checked_add(
                        _checked_add(
                            len(key.id.as_bytes()),
                            len(key.stream.journal.as_bytes()),
                        ),
                        len(key.stream.aggregate.as_bytes()),
                    )
                    if required > identity_limit.value():
                        raise MemoryError(
                            MemoryError.ValueTooLarge,
                            required,
                            identity_limit.value(),
                        )
                except error:
                    raise ProjectionStoreError.memory(error)
        if expected and checkpoint.value() < expected.value().value():
            raise ProjectionStoreError.checkpoint_regression()
        var response: ProjectionSnapshot[Self.S]
        try:
            response = ProjectionSnapshot(
                key.try_clone(), version, checkpoint, state.try_clone()
            )
        except error:
            raise ProjectionStoreError.memory(error)
        if growing:
            try:
                index = gate.state[].snapshots.grow()
            except error:
                raise ProjectionStoreError.memory(error)
        var retired: Optional[ProjectionSnapshot[Self.S]] = None
        if gate.state[].snapshots.get(index):
            retired = gate.state[].snapshots.get(index).take()
        gate.state[].snapshots.get(index) = ProjectionSnapshot(
            key^, version, checkpoint, state^
        )
        _ = gate^
        _ = retired^
        return ProjectionWrite[Self.S].committed(response^)


struct MemoryProjectionOperation[S: Movable & Deinitable, capacity: Int](
    PendingOperation, UnsafeAuditedCapture
):
    comptime A = ProjectionResponse[Self.S]
    comptime E = FailureReason[ProjectionStoreError]
    var store: MemoryProjectionStore[Self.S, Self.capacity]
    var request: Optional[ProjectionRequest[Self.S]]

    def __init__(
        out self,
        var store: MemoryProjectionStore[Self.S, Self.capacity],
        var request: ProjectionRequest[Self.S],
    ):
        self.store = store^
        self.request = request^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[ProjectionSnapshot[Self.S]]()

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))

    def request_interrupt(mut self):
        pass

    def settle_driver_loss(mut self) -> Self.E:
        return self.driver_lost()

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        if context.interrupted():
            return Outcome[Self.A, Self.E].failure(self.cancelled())
        if not self.request:
            return Outcome[Self.A, Self.E].failure(
                Self.E.expected(ProjectionStoreError.input_consumed())
            )
        var request = self.request.take()
        if request.kind == ProjectionRequest[Self.S].Load:
            try:
                return Outcome[Self.A, Self.E].success(
                    Self.A(request.kind, self.store.load(request.key))
                )
            except error:
                return Outcome[Self.A, Self.E].failure(
                    Self.E.refused(
                        Refusal(error.requested, error.available, 0, error.code)
                    )
                )
        if (
            request.kind == ProjectionRequest[Self.S].CompareExchange
            and request.next
        ):
            try:
                return Outcome[Self.A, Self.E].success(
                    Self.A(
                        request.kind,
                        None,
                        self.store.compare_exchange(
                            request.key, request.expected, request.next.take()
                        ),
                    )
                )
            except error:
                return Outcome[Self.A, Self.E].failure(Self.E.expected(error^))
        return Outcome[Self.A, Self.E].failure(
            Self.E.expected(ProjectionStoreError.input_consumed())
        )


@fieldwise_init
struct _ProjectionCall[P: AtomicProjectionStore](
    PendingOperation, UnsafeAuditedCapture
):
    comptime A = ProjectionResponse[Self.P.State]
    comptime E = FailureReason[Self.P.Error]
    var operation: Optional[Self.P.Operation]
    var initial: Optional[Self.E]

    @staticmethod
    @inline(.always)
    def audit_capture():
        comptime assert (
            Self.P.Operation.A == Self.A
        ), "projection response must match"
        comptime assert (
            Self.P.Operation.E == Self.E
        ), "projection error must match"
        require_owned_capture[Self.P.Operation]()
        require_owned_capture[Self.P.Error]()

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))

    def request_interrupt(mut self):
        if case .some(ref operation) = self.operation:
            operation.request_interrupt()

    def settle_driver_loss(mut self) -> Self.E:
        comptime assert (
            Self.P.Operation.E == Self.E
        ), "projection error must match"
        if case .some(ref operation) = self.operation:
            return rebind_var[Self.E](operation.settle_driver_loss())
        return self.driver_lost()

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        comptime assert (
            Self.P.Operation.A == Self.A
        ), "projection response must match"
        comptime assert (
            Self.P.Operation.E == Self.E
        ), "projection error must match"
        if self.initial:
            return Outcome[Self.A, Self.E].failure(self.initial.take())
        if case .some(ref operation) = self.operation:
            return rebind_var[Optional[Outcome[Self.A, Self.E]]](
                operation.poll(context)
            )
        return None


def _start_projection[
    C: Movable & Deinitable,
    R: HasMemory & HasProjectionStore,
    request: def(C, mut R) thin -> Outcome[
        ProjectionRequest[R.ProjectionStore.State], R.ProjectionStore.Error
    ],
](capture: C, mut env: R) -> _ProjectionCall[R.ProjectionStore]:
    var made = request(capture, env)
    var input: ProjectionRequest[R.ProjectionStore.State]
    try:
        input = made^.take()
    except error:
        return _ProjectionCall[R.ProjectionStore](
            None, FailureReason[R.ProjectionStore.Error].expected(error^)
        )
    try:
        return _ProjectionCall[R.ProjectionStore](
            env.projection_store().start(input^), None
        )
    except error:
        return _ProjectionCall[R.ProjectionStore](
            None,
            FailureReason[R.ProjectionStore.Error].refused(
                Refusal(error.requested, error.available, 0, error.code)
            ),
        )


def projection_call[
    C: Movable & Deinitable,
    R: HasMemory & HasProjectionStore,
    request: def(C, mut R) thin -> Outcome[
        ProjectionRequest[R.ProjectionStore.State], R.ProjectionStore.Error
    ],
    on_memory: def(MemoryError) thin -> R.ProjectionStore.Error,
](var capture: C, mut construction: PreparedMemory) -> Effect[
    ProjectionResponse[R.ProjectionStore.State], R.ProjectionStore.Error, R
]:
    comptime assert (
        R.ProjectionStore.Operation.A
        == ProjectionResponse[R.ProjectionStore.State]
    ), "projection response must match"
    comptime assert (
        R.ProjectionStore.Operation.E == FailureReason[R.ProjectionStore.Error]
    ), "projection error must match"
    return Effect[
        ProjectionResponse[R.ProjectionStore.State], R.ProjectionStore.Error, R
    ].pending_reason[
        C,
        _ProjectionCall[R.ProjectionStore],
        _start_projection[C, R, request],
        on_memory,
    ](
        capture^, construction
    )


__extension ProjectionSnapshot:
    def into_parts(
        deinit self,
    ) -> Tuple[
        ProjectionKey, ProjectionVersion, JournalCursor, SharedSlot[Self.S]
    ]:
        return self.key^, self.version, self.checkpoint, self.state^


from std.atomic import Atomic
from ..core.computation import EffectConstruction
from ..core.defect import LibraryDefect


struct _OwnedProjectionRequest[S: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var claimed: Atomic[Int]
    var request: Optional[ProjectionRequest[Self.S]]

    def __init__(out self, var request: ProjectionRequest[Self.S]):
        self.claimed = Atomic(0)
        self.request = request^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[ProjectionRequest[Self.S]]()


def _start_owned_projection[
    R: HasMemory & HasProjectionStore
](
    owner: SharedSlot[_OwnedProjectionRequest[R.ProjectionStore.State]],
    mut environment: R,
    context: RunContext,
) raises MemoryError -> _ProjectionCall[R.ProjectionStore]:
    comptime Reason = FailureReason[R.ProjectionStore.Error]
    if context.interrupted():
        return _ProjectionCall[R.ProjectionStore](None, Reason.interrupted())
    var pointer = owner._unsafe_mut_pointer()
    var expected = 0
    if (
        not pointer[].claimed.compare_exchange(expected, 1)
        or not pointer[].request
    ):
        return _ProjectionCall[R.ProjectionStore](
            None,
            Reason.defected(Defect.library(LibraryDefect.SyncCallbackConsumed)),
        )
    try:
        return _ProjectionCall[R.ProjectionStore](
            environment.projection_store().start(pointer[].request.take()), None
        )
    except error:
        return _ProjectionCall[R.ProjectionStore](
            None, Reason.refused(Refusal.from_memory(error))
        )


def _map_projection_error[
    P: Movable & Deinitable, E: Movable & Deinitable, map: def(var P) thin -> E
](unused: NoneType, var error: P) -> E:
    return map(error^)


def projection_request_with_storage[
    E: Movable & Deinitable,
    R: HasMemory & HasProjectionStore,
    map: def(var R.ProjectionStore.Error) thin -> E,
](
    construction: EffectConstruction[E, R],
    var request: ProjectionRequest[R.ProjectionStore.State],
) -> Effect[ProjectionResponse[R.ProjectionStore.State], E, R]:
    comptime assert (
        R.ProjectionStore.Operation.A
        == ProjectionResponse[R.ProjectionStore.State]
    )
    comptime assert (
        R.ProjectionStore.Operation.E == FailureReason[R.ProjectionStore.Error]
    )
    try:
        var owner = (
            construction.memory()
            .reserve[_OwnedProjectionRequest[R.ProjectionStore.State]]()
            .initialize(
                _OwnedProjectionRequest[R.ProjectionStore.State](request^)
            )
            .share()
        )
        var raw = Effect[
            ProjectionResponse[R.ProjectionStore.State],
            R.ProjectionStore.Error,
            R,
        ].pending_reason_unclassified[
            SharedSlot[_OwnedProjectionRequest[R.ProjectionStore.State]],
            _ProjectionCall[R.ProjectionStore],
            _start_owned_projection[R],
        ](
            owner^, construction.memory()
        )
        return raw^.map_error_with_storage[
            NoneType, E, _map_projection_error[R.ProjectionStore.Error, E, map]
        ](construction, None)
    except error:
        return .construction_refused(construction, error^)


__extension _ProjectionCall:
    def settle_driver_loss_outcome(mut self) -> Outcome[Self.A, Self.E]:
        if self.initial:
            return .failure(self.initial.take())
        if self.operation:
            return rebind_var[Outcome[Self.A, Self.E]](
                self.operation.value().settle_driver_loss_outcome()
            )
        return .failure(self.driver_lost())


def _bytes_less(
    left: Span[mut=False, UInt8, _], right: Span[mut=False, UInt8, _]
) -> Bool:
    for index in range(min(len(left), len(right))):
        if left[index] != right[index]:
            return left[index] < right[index]
    return len(left) < len(right)


def _key_less(left: ProjectionKey, right: ProjectionKey) -> Bool:
    if left.id != right.id:
        return _bytes_less(left.id.as_bytes(), right.id.as_bytes())
    if left.stream.journal != right.stream.journal:
        return _bytes_less(
            left.stream.journal.as_bytes(), right.stream.journal.as_bytes()
        )
    return _bytes_less(
        left.stream.aggregate.as_bytes(), right.stream.aggregate.as_bytes()
    )


__extension MemoryProjectionStore:
    @staticmethod
    def restore(
        limit: Int,
        memory: PreparedMemory,
        snapshots: Span[mut=False, ProjectionSnapshot[Self.S], _],
    ) raises ProjectionStoreError -> Self:
        var store: Self
        try:
            store = Self.new(limit, memory)
        except error:
            raise ProjectionStoreError.memory(error)
        for index in range(len(snapshots)):
            var snapshot: ProjectionSnapshot[Self.S]
            try:
                snapshot = snapshots[index].try_clone()
            except error:
                raise ProjectionStoreError.memory(error)
            var decision = store.compare_exchange(
                snapshots[index].key, None, snapshot^
            )
            if decision.kind() != ProjectionWrite[Self.S].Committed:
                raise ProjectionStoreError.duplicate_snapshot()
        return store^
