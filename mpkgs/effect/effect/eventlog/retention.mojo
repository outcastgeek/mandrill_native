"""Authority-bound compaction permits revalidate current replay and consumers."""
from std.utils.lock import BlockingSpinLock
from .types import JournalStream, JournalCursor, RetentionConsumerId
from ..memory.storage import SharedSlot, PreparedMemory, MemoryError
from ..core.capture import UnsafeAuditedCapture, require_owned_capture


struct FixedRetentionError(ImplicitlyCopyable, Movable, Writable):
    comptime ConsumerRegression = 1
    comptime SnapshotRegression = 2
    comptime MissingReplayPolicy = 3
    comptime ConsumerBehind = 4
    comptime ReplayBehind = 5
    comptime Capacity = 6
    var code: Int

    def __init__(out self, code: Int):
        self.code = code


@fieldwise_init
struct FixedReplayRetention(ImplicitlyCopyable, Movable):
    comptime Snapshot = 1
    comptime DiscardHistory = 2
    var kind: Int
    var checkpoint: JournalCursor


@fieldwise_init
struct _Consumer(Movable):
    var id: RetentionConsumerId
    var checkpoint: JournalCursor


struct _Policy[consumer_capacity: Int](Movable, UnsafeAuditedCapture):
    var stream: JournalStream
    var consumers: Array[Optional[_Consumer], Self.consumer_capacity]
    var replay: Int
    var snapshot: JournalCursor

    def __init__(out self, var stream: JournalStream):
        self.stream = stream^
        self.consumers = Array[Optional[_Consumer], Self.consumer_capacity]()
        self.replay = 0
        self.snapshot = JournalCursor(0)

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[JournalStream]()
        require_owned_capture[RetentionConsumerId]()


struct _AuthorityState[streams: Int, consumers: Int](
    Movable, UnsafeAuditedCapture
):
    var lock: BlockingSpinLock
    var policies: Array[Optional[_Policy[Self.consumers]], Self.streams]

    def __init__(out self):
        comptime assert (
            Self.streams > 0 and Self.consumers >= 0
        ), "invalid retention capacity"
        self.lock = BlockingSpinLock()
        self.policies = Array[Optional[_Policy[Self.consumers]], Self.streams]()

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[JournalStream]()
        require_owned_capture[RetentionConsumerId]()


struct _AuthorityGate[streams: Int, consumers: Int, origin: ImmOrigin](Movable):
    var state: Pointer[
        _AuthorityState[Self.streams, Self.consumers], MutUnsafeUntrackedOrigin
    ]
    var owner: ImmPointer[
        SharedSlot[_AuthorityState[Self.streams, Self.consumers]], Self.origin
    ]
    var token: Int

    def __init__(
        out self,
        owner: ImmPointer[
            SharedSlot[_AuthorityState[Self.streams, Self.consumers]],
            Self.origin,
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


def _policy_index[
    streams: Int, consumers: Int
](state: _AuthorityState[streams, consumers], stream: JournalStream) -> Int:
    for index in range(streams):
        if case .some(policy) = state.policies[index]:
            if policy.stream.equals(stream):
                return index
    return -1


def _policy_vacant[
    streams: Int, consumers: Int
](state: _AuthorityState[streams, consumers]) -> Int:
    for index in range(streams):
        if not state.policies[index]:
            return index
    return -1


def _validate[
    streams: Int, consumers: Int
](
    state: _AuthorityState[streams, consumers],
    stream: JournalStream,
    through: JournalCursor,
) raises FixedRetentionError:
    var index = _policy_index(state, stream)
    if index < 0:
        raise FixedRetentionError(FixedRetentionError.MissingReplayPolicy)
    ref policy = state.policies[index].value()
    if policy.replay == 0:
        raise FixedRetentionError(FixedRetentionError.MissingReplayPolicy)
    if (
        policy.replay == FixedReplayRetention.Snapshot
        and policy.snapshot.value() < through.value()
    ):
        raise FixedRetentionError(FixedRetentionError.ReplayBehind)
    for offset in range(consumers):
        if case .some(consumer) = policy.consumers[offset]:
            if consumer.checkpoint.value() < through.value():
                raise FixedRetentionError(FixedRetentionError.ConsumerBehind)


@fieldwise_init
struct FixedCompactionPermit[streams: Int, consumers: Int](
    Movable, UnsafeAuditedCapture
):
    var _authority: SharedSlot[_AuthorityState[Self.streams, Self.consumers]]
    var stream: JournalStream
    var through: JournalCursor

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[JournalStream]()
        require_owned_capture[RetentionConsumerId]()


struct FixedMemoryRetentionAuthority[streams: Int, consumers: Int](
    Movable, UnsafeAuditedCapture
):
    var _state: SharedSlot[_AuthorityState[Self.streams, Self.consumers]]

    def __init__(
        out self,
        var state: SharedSlot[_AuthorityState[Self.streams, Self.consumers]],
    ):
        self._state = state^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[JournalStream]()
        require_owned_capture[RetentionConsumerId]()

    @staticmethod
    def prepare(memory: PreparedMemory) raises MemoryError -> Self:
        return Self(
            memory.reserve[_AuthorityState[Self.streams, Self.consumers]]()
            .initialize(_AuthorityState[Self.streams, Self.consumers]())
            .share()
        )

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._state.try_clone())

    def register(
        self,
        var stream: JournalStream,
        var consumer: RetentionConsumerId,
        checkpoint: JournalCursor,
    ) raises FixedRetentionError:
        var gate = _AuthorityGate(Pointer(to=self._state))
        var index = _policy_index(gate.state[], stream)
        if index < 0:
            index = _policy_vacant(gate.state[])
            if index < 0 or Self.consumers == 0:
                raise FixedRetentionError(FixedRetentionError.Capacity)
            var policy = _Policy[Self.consumers](stream^)
            policy.consumers[0] = _Consumer(consumer^, checkpoint)
            gate.state[].policies[index] = policy^
            return
        var policy = Pointer(to=gate.state[].policies[index].value())
        var vacant = -1
        for offset in range(Self.consumers):
            if case .some(prior) = policy[].consumers[offset]:
                if prior.id == consumer:
                    if checkpoint.value() < prior.checkpoint.value():
                        raise FixedRetentionError(
                            FixedRetentionError.ConsumerRegression
                        )
                    var changed = policy[].consumers[offset].take()
                    changed.checkpoint = checkpoint
                    policy[].consumers[offset] = changed^
                    return
            elif vacant < 0:
                vacant = offset
        if vacant < 0:
            raise FixedRetentionError(FixedRetentionError.Capacity)
        policy[].consumers[vacant] = _Consumer(consumer^, checkpoint)

    def replay_policy(
        self, var stream: JournalStream, replay: FixedReplayRetention
    ) raises FixedRetentionError:
        if (
            replay.kind != FixedReplayRetention.Snapshot
            and replay.kind != FixedReplayRetention.DiscardHistory
        ):
            raise FixedRetentionError(FixedRetentionError.MissingReplayPolicy)
        var gate = _AuthorityGate(Pointer(to=self._state))
        var index = _policy_index(gate.state[], stream)
        if index < 0:
            index = _policy_vacant(gate.state[])
            if index < 0:
                raise FixedRetentionError(FixedRetentionError.Capacity)
            var policy = _Policy[Self.consumers](stream^)
            policy.replay = replay.kind
            policy.snapshot = replay.checkpoint
            gate.state[].policies[index] = policy^
            return
        var policy = Pointer(to=gate.state[].policies[index].value())
        if (
            policy[].replay == FixedReplayRetention.Snapshot
            and replay.kind == FixedReplayRetention.Snapshot
            and replay.checkpoint.value() < policy[].snapshot.value()
        ):
            raise FixedRetentionError(FixedRetentionError.SnapshotRegression)
        policy[].replay = replay.kind
        policy[].snapshot = replay.checkpoint

    def permit(
        self, var stream: JournalStream, through: JournalCursor
    ) raises MemoryError -> FixedCompactionPermit[Self.streams, Self.consumers]:
        # As in Rust, issuance retains the authority; the journal validates its
        # current policies at compaction, including registrations made later.
        return FixedCompactionPermit[Self.streams, Self.consumers](
            self._state.try_clone(), stream^, through
        )


# Preserve the fixed-capacity module API.
comptime RetentionError = FixedRetentionError
comptime ReplayRetention = FixedReplayRetention
comptime CompactionPermit = FixedCompactionPermit
comptime MemoryRetentionAuthority = FixedMemoryRetentionAuthority
