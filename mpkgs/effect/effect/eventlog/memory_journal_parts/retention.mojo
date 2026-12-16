"""Unbounded logical retention registration, funded by selected R memory."""
from std.utils import Variant
from std.utils.lock import BlockingSpinLock, BlockingScopedLock
from ...memory.storage import PreparedMemory, MemoryError, SharedSlot
from ...memory.buffer import PreparedValues
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ..types import JournalStream, JournalCursor, RetentionConsumerId


def _reserve_geometric[
    T: Movable & Deinitable
](
    mut values: PreparedValues[T], memory: PreparedMemory, required: Int
) raises MemoryError:
    if required < 0:
        raise MemoryError(MemoryError.InvalidRange)
    var cap = values.capacity()
    if required <= cap:
        return
    var doubled = cap * 2 if cap <= Int.max // 2 else required
    var target = max(required, doubled)
    if target > required:
        try:
            values.reserve_capacity(memory, target)
            return
        except:
            pass
    values.reserve_capacity(memory, required)


@fieldwise_init
struct _Tag[code: Int](ImplicitlyCopyable):
    pass


struct RetentionError(Equatable, ImplicitlyCopyable):
    comptime ConsumerRegression = 1
    comptime SnapshotRegression = 2
    comptime MissingReplayPolicy = 3
    comptime ConsumerBehind = 4
    comptime ReplayBehind = 5
    var _arm: Variant[_Tag[1], _Tag[2], _Tag[3], _Tag[4], _Tag[5]]

    def __init__(
        out self, var arm: Variant[_Tag[1], _Tag[2], _Tag[3], _Tag[4], _Tag[5]]
    ):
        self._arm = arm^

    @staticmethod
    def consumer_regression() -> Self:
        return Self(_Tag[1]())

    @staticmethod
    def snapshot_regression() -> Self:
        return Self(_Tag[2]())

    @staticmethod
    def missing_replay_policy() -> Self:
        return Self(_Tag[3]())

    @staticmethod
    def consumer_behind() -> Self:
        return Self(_Tag[4]())

    @staticmethod
    def replay_behind() -> Self:
        return Self(_Tag[5]())

    def kind(self) -> Int:
        comptime for code in range(1, 6):
            if self._arm.isa[_Tag[code]]():
                return code
        return 0

    def __eq__(self, other: Self) -> Bool:
        return self.kind() == other.kind()


@fieldwise_init
struct _Snapshot(ImplicitlyCopyable):
    var checkpoint: JournalCursor


struct ReplayRetention(ImplicitlyCopyable):
    var _arm: Variant[_Snapshot, _Tag[0]]

    def __init__(out self, var arm: Variant[_Snapshot, _Tag[0]]):
        self._arm = arm^

    @staticmethod
    def snapshot(checkpoint: JournalCursor) -> Self:
        return Self(_Snapshot(checkpoint))

    @staticmethod
    def discard_history() -> Self:
        return Self(_Tag[0]())

    def checkpoint(self) -> Optional[JournalCursor]:
        if self._arm.isa[_Snapshot]():
            return self._arm[_Snapshot].checkpoint
        return None


@fieldwise_init
struct _Consumer(Movable):
    var id: RetentionConsumerId
    var checkpoint: JournalCursor


@fieldwise_init
struct _Policy(Movable):
    var stream: JournalStream
    var consumers: PreparedValues[_Consumer]
    var replay: Optional[ReplayRetention]


struct RetentionState(Movable):
    var gate: BlockingSpinLock
    var policies: PreparedValues[_Policy]
    var memory: PreparedMemory

    def __init__(out self, memory: PreparedMemory) raises MemoryError:
        self.gate = BlockingSpinLock()
        self.policies = PreparedValues[_Policy](memory, 0)
        self.memory = memory.try_clone()

    def find(self, stream: JournalStream) -> Int:
        for index in range(len(self.policies)):
            if self.policies.as_span()[index].stream.equals(stream):
                return index
        return -1

    def validate(
        self, stream: JournalStream, through: JournalCursor
    ) raises RetentionError:
        var index = self.find(stream)
        if index < 0:
            raise RetentionError.missing_replay_policy()
        ref policy = self.policies.as_span()[index]
        if not policy.replay:
            raise RetentionError.missing_replay_policy()
        var snapshot = policy.replay.value().checkpoint()
        if snapshot and snapshot.value().value() < through.value():
            raise RetentionError.replay_behind()
        for offset in range(len(policy.consumers)):
            if (
                policy.consumers.as_span()[offset].checkpoint.value()
                < through.value()
            ):
                raise RetentionError.consumer_behind()


@fieldwise_init
struct CompactionPermit(Movable, UnsafeAuditedCapture):
    var _authority: SharedSlot[RetentionState]
    var stream: JournalStream
    var through: JournalCursor

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[JournalStream]()


@fieldwise_init
struct MemoryRetentionAuthority(Movable, UnsafeAuditedCapture):
    var _state: SharedSlot[RetentionState]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[JournalStream]()
        require_owned_capture[RetentionConsumerId]()

    @staticmethod
    def new(memory: PreparedMemory) raises MemoryError -> Self:
        return Self(
            memory.reserve[RetentionState]()
            .initialize(RetentionState(memory))
            .share()
        )

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._state.try_clone())

    def register(
        self,
        var stream: JournalStream,
        var consumer: RetentionConsumerId,
        checkpoint: JournalCursor,
    ) raises Variant[RetentionError, MemoryError]:
        var state = self._state._unsafe_mut_pointer()
        with BlockingScopedLock(state[].gate):
            self._register_locked(state[], stream^, consumer^, checkpoint)

    def _register_locked(
        self,
        mut state: RetentionState,
        var stream: JournalStream,
        var consumer: RetentionConsumerId,
        checkpoint: JournalCursor,
    ) raises Variant[RetentionError, MemoryError]:
        var index = state.find(stream)
        if index < 0:
            var consumers = PreparedValues[_Consumer](state.memory, 1)
            consumers.append(_Consumer(consumer^, checkpoint))
            _reserve_geometric(
                state.policies, state.memory, len(state.policies) + 1
            )
            state.policies.append(_Policy(stream^, consumers^, None))
            return
        ref policy = state.policies._unsafe_at(index)
        for offset in range(len(policy.consumers)):
            ref prior = policy.consumers._unsafe_at(offset)
            if prior.id == consumer:
                if checkpoint.value() < prior.checkpoint.value():
                    raise RetentionError.consumer_regression()
                prior.checkpoint = checkpoint
                return
        _reserve_geometric(
            policy.consumers, state.memory, len(policy.consumers) + 1
        )
        policy.consumers.append(_Consumer(consumer^, checkpoint))

    def replay_policy(
        self, var stream: JournalStream, replay: ReplayRetention
    ) raises Variant[RetentionError, MemoryError]:
        var state = self._state._unsafe_mut_pointer()
        with BlockingScopedLock(state[].gate):
            self._replay_locked(state[], stream^, replay)

    def _replay_locked(
        self,
        mut state: RetentionState,
        var stream: JournalStream,
        replay: ReplayRetention,
    ) raises Variant[RetentionError, MemoryError]:
        var index = state.find(stream)
        if index < 0:
            var consumers = PreparedValues[_Consumer](state.memory, 0)
            _reserve_geometric(
                state.policies, state.memory, len(state.policies) + 1
            )
            state.policies.append(_Policy(stream^, consumers^, replay))
            return
        ref policy = state.policies._unsafe_at(index)
        if policy.replay:
            var previous = policy.replay.value().checkpoint()
            var next = replay.checkpoint()
            if (
                previous
                and next
                and next.value().value() < previous.value().value()
            ):
                raise RetentionError.snapshot_regression()
        policy.replay = replay

    def permit(
        self, var stream: JournalStream, through: JournalCursor
    ) raises MemoryError -> CompactionPermit:
        return CompactionPermit(self._state.try_clone(), stream^, through)
