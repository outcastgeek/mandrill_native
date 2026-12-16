"""Process-local atomic accounting; all inventories grow from selected R memory."""
from std.utils.lock import BlockingSpinLock, BlockingScopedLock
from .policy import *
from .policy import _Token, AdaptiveWindowPolicy
from .provider import RateLimitStore, _Ready
from ...memory.storage import (
    PreparedMemory,
    MemoryError,
    SharedSlot,
    BufferLease,
)
from ...cache.index import CacheList
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...core.computation import Exit


# The counter is private; its policy selects which initialized fields are used.
struct _Entry(Movable):
    var key: SharedSlot[BufferLease]
    var policy: RateLimitPolicy
    var window: Int128
    var used: UInt64
    var tokens: UInt64
    var remainder: UInt128
    var last: UtcMillis
    var current: UInt64
    var last_feedback: Optional[Tuple[Int64, UInt64]]

    def __init__(
        out self,
        var key: SharedSlot[BufferLease],
        policy: RateLimitPolicy,
        now: UtcMillis,
    ):
        self.key = key^
        self.policy = policy.copy()
        self.window = _window(now, policy.period())
        self.used = 0
        self.tokens = policy.maximum()
        self.remainder = 0
        self.last = now
        self.current = policy.maximum()
        self.last_feedback = None
        if policy.is_adaptive():
            self.current = policy._arm[AdaptiveWindowPolicy].initial()

    def acquire(
        mut self, now: UtcMillis, cost: PositiveRate
    ) raises MemoryRateLimitError -> RateLimitDecision:
        if self.policy.is_token():
            return self.token(now, cost)
        var observed = _window(now, self.policy.period())
        if observed < self.window:
            raise MemoryRateLimitError(3)
        if self.policy.is_adaptive() and cost.value() > self.current:
            return _adaptation(cost, self.current)
        var capacity = self.current
        var used = self.used if observed == self.window else UInt64(0)
        var remaining = capacity - min(used, capacity)
        var decision: RateLimitDecision
        if cost.value() <= remaining:
            decision = .allowed(remaining - cost.value())
        else:
            var next = (observed + 1) * Int128(self.policy.period())
            var wait = next - Int128(now.value())
            if wait < 0 or wait > Int128(UInt64.max):
                raise MemoryRateLimitError(4)
            decision = .denied(
                remaining, Duration.from_milliseconds(UInt64(wait))
            )
        self.window = observed
        self.used = used + cost.value() if cost.value() <= remaining else used
        return decision^

    def token(
        mut self, now: UtcMillis, cost: PositiveRate
    ) raises MemoryRateLimitError -> RateLimitDecision:
        var elapsed = Int128(now.value()) - Int128(self.last.value())
        if elapsed < 0:
            raise MemoryRateLimitError(3)
        var capacity = self.policy.maximum()
        var refill = self.policy._arm[_Token].refill.value()
        var period = UInt128(self.policy.period())
        var elapsed_u = UInt128(elapsed)
        if elapsed_u > UInt128.max // UInt128(refill):
            raise MemoryRateLimitError(4)
        var produced = elapsed_u * UInt128(refill)
        if produced > UInt128.max - self.remainder:
            raise MemoryRateLimitError(4)
        produced += self.remainder
        var whole = produced // period
        if self.tokens > capacity:
            raise MemoryRateLimitError(4)
        var room = capacity - self.tokens
        var available: UInt64
        var fraction: UInt128
        if whole >= UInt128(room):
            available = capacity
            fraction = 0
        else:
            available = self.tokens + UInt64(whole)
            fraction = produced % period
        var decision: RateLimitDecision
        if available >= cost.value():
            decision = .allowed(available - cost.value())
        else:
            var needed = UInt128(cost.value() - available) * period
            if needed < fraction:
                raise MemoryRateLimitError(4)
            needed -= fraction
            var delay = needed // UInt128(refill) + UInt128(
                needed % UInt128(refill) != 0
            )
            if delay > UInt128(UInt64.max):
                raise MemoryRateLimitError(4)
            decision = .denied(
                available, Duration.from_milliseconds(UInt64(delay))
            )
        self.tokens = (
            available - cost.value() if available >= cost.value() else available
        )
        self.remainder = fraction
        self.last = now
        return decision^

    def feedback(
        mut self, report: AdaptiveFeedback
    ) raises MemoryRateLimitError -> FeedbackOutcome:
        if not self.policy.is_adaptive():
            raise MemoryRateLimitError(2)
        var order = (report.instant.value(), report.ordinal.value())
        if self.last_feedback:
            var previous = self.last_feedback.value()
            if order[0] < previous[0] or (
                order[0] == previous[0] and order[1] <= previous[1]
            ):
                return _feedback(False, self.current)
        var policy = self.policy._arm[AdaptiveWindowPolicy]
        var next: UInt64
        if report.signal.is_healthy():
            next = self.current + min(
                policy.maximum() - self.current, policy.increase()
            )
        else:
            next = max(
                self.current - min(self.current, policy.decrease()),
                policy.minimum(),
            )
        if next == 0:
            raise MemoryRateLimitError(4)
        self.current = next
        self.last_feedback = order
        return _feedback(True, next)


def _window(now: UtcMillis, period: UInt64) -> Int128:
    var value = Int128(now.value())
    var length = Int128(period)
    if value < 0:
        return -((-value + length - 1) // length)
    return value // length


def _adaptation(
    cost: PositiveRate, current: UInt64
) raises MemoryRateLimitError -> RateLimitDecision:
    var positive: PositiveRate
    try:
        positive = PositiveRate(current)
    except:
        raise MemoryRateLimitError(4)
    return .adaptation_required(cost, positive)


def _feedback(
    applied: Bool, current: UInt64
) raises MemoryRateLimitError -> FeedbackOutcome:
    var positive: PositiveRate
    try:
        positive = PositiveRate(current)
    except:
        raise MemoryRateLimitError(4)
    if applied:
        return .applied(positive)
    return .ignored_stale(positive)


def _same(
    left: SharedSlot[BufferLease], right: SharedSlot[BufferLease]
) -> Bool:
    if len(left.value()) != len(right.value()):
        return False
    var a = Pointer[UInt8, origin_of(left)](
        unsafe_from_address=left.value().address()
    )
    var b = Pointer[UInt8, origin_of(right)](
        unsafe_from_address=right.value().address()
    )
    for index in range(len(left.value())):
        if a[unsafe_offset=index] != b[unsafe_offset=index]:
            return False
    return True


struct _State(Movable, UnsafeAuditedCapture):
    var gate: BlockingSpinLock
    var entries: CacheList[_Entry]
    var capacity: RateLimitStoreCapacity

    def __init__(
        out self, capacity: RateLimitStoreCapacity, controls: PreparedMemory
    ) raises MemoryError:
        self.gate = BlockingSpinLock()
        self.entries = CacheList[_Entry](controls)
        self.capacity = capacity

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[SharedSlot[BufferLease]]()


@fieldwise_init
struct MemoryRateLimitStore(RateLimitStore, UnsafeAuditedCapture):
    comptime Error = MemoryRateLimitError
    comptime Acquire = _Ready[RateLimitDecision]
    comptime Feedback = _Ready[FeedbackOutcome]
    var _state: SharedSlot[_State]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[_State]()

    @staticmethod
    def new(
        capacity: RateLimitStoreCapacity, controls: PreparedMemory
    ) raises MemoryError -> Self:
        return Self(
            controls.reserve[_State]()
            .initialize(_State(capacity, controls))
            .share()
        )

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._state.try_clone())

    def acquire(
        self,
        var key: SharedSlot[BufferLease],
        policy: RateLimitPolicy,
        now: UtcMillis,
        cost: PositiveRate,
        controls: PreparedMemory,
    ) raises MemoryError -> Self.Acquire:
        if cost.value() > policy.maximum():
            var maximum: PositiveRate
            try:
                maximum = PositiveRate(policy.maximum())
            except:
                return Self.Acquire(
                    Exit[RateLimitDecision, Self.Error].failure(
                        .expected(MemoryRateLimitError(4))
                    )
                )
            return Self.Acquire(
                Exit[RateLimitDecision, Self.Error].success(
                    .impossible_cost(cost, maximum)
                )
            )
        var state = self._state._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=state[].gate)):
            for index in range(len(state[].entries)):
                ref entry = state[].entries.ordinary._unsafe_at(index)
                if _same(entry.key, key):
                    if not entry.policy.equals(policy):
                        return Self.Acquire(
                            Exit[RateLimitDecision, Self.Error].failure(
                                .expected(MemoryRateLimitError(2))
                            )
                        )
                    try:
                        return Self.Acquire(
                            Exit[RateLimitDecision, Self.Error].success(
                                entry.acquire(now, cost)
                            )
                        )
                    except error:
                        return Self.Acquire(
                            Exit[RateLimitDecision, Self.Error].failure(
                                .expected(error)
                            )
                        )
            if not state[].capacity.has_room(len(state[].entries)):
                return Self.Acquire(
                    Exit[RateLimitDecision, Self.Error].failure(
                        .expected(MemoryRateLimitError(1))
                    )
                )
            var entry = _Entry(key^, policy, now)
            var decision: RateLimitDecision
            try:
                decision = entry.acquire(now, cost)
            except error:
                return Self.Acquire(
                    Exit[RateLimitDecision, Self.Error].failure(
                        .expected(error)
                    )
                )
            state[].entries.try_reserve_additional(1)
            state[].entries.push_reserved(entry^)
            return Self.Acquire(
                Exit[RateLimitDecision, Self.Error].success(decision^)
            )

    def feedback(
        self,
        var key: SharedSlot[BufferLease],
        policy: AdaptiveWindowPolicy,
        report: AdaptiveFeedback,
        controls: PreparedMemory,
    ) raises MemoryError -> Self.Feedback:
        var expected = RateLimitPolicy.adaptive_window(policy)
        var state = self._state._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=state[].gate)):
            for index in range(len(state[].entries)):
                ref entry = state[].entries.ordinary._unsafe_at(index)
                if _same(entry.key, key):
                    if not entry.policy.equals(expected):
                        return Self.Feedback(
                            Exit[FeedbackOutcome, Self.Error].failure(
                                .expected(MemoryRateLimitError(2))
                            )
                        )
                    try:
                        return Self.Feedback(
                            Exit[FeedbackOutcome, Self.Error].success(
                                entry.feedback(report)
                            )
                        )
                    except error:
                        return Self.Feedback(
                            Exit[FeedbackOutcome, Self.Error].failure(
                                .expected(error)
                            )
                        )
            if not state[].capacity.has_room(len(state[].entries)):
                return Self.Feedback(
                    Exit[FeedbackOutcome, Self.Error].failure(
                        .expected(MemoryRateLimitError(1))
                    )
                )
            var entry = _Entry(key^, expected, report.instant)
            var decision: FeedbackOutcome
            try:
                decision = entry.feedback(report)
            except error:
                return Self.Feedback(
                    Exit[FeedbackOutcome, Self.Error].failure(.expected(error))
                )
            state[].entries.try_reserve_additional(1)
            state[].entries.push_reserved(entry^)
            return Self.Feedback(
                Exit[FeedbackOutcome, Self.Error].success(decision^)
            )


from ...scope.layer import Layer
from ...scope.owner import ScopeOwner
from ...core.outcome import Outcome


@fieldwise_init
struct _LayerFactory(Movable, UnsafeAuditedCapture):
    var capacity: RateLimitStoreCapacity
    var controls: PreparedMemory

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[PreparedMemory]()

    @staticmethod
    def build[
        I: Movable & Deinitable,
        E: Movable & Deinitable,
        on_memory: def(MemoryError) thin -> E,
    ](factory: Self, mut scope: ScopeOwner[E], mut input: I) -> Outcome[
        MemoryRateLimitStore, E
    ]:
        try:
            return .success(
                MemoryRateLimitStore.new(factory.capacity, factory.controls)
            )
        except error:
            return .failure(on_memory(error))


__extension MemoryRateLimitStore:
    @staticmethod
    def layer[
        I: Movable & Deinitable,
        E: Movable & Deinitable,
        on_memory: def(MemoryError) thin -> E,
    ](
        capacity: RateLimitStoreCapacity, controls: PreparedMemory
    ) raises MemoryError -> Layer[I, E, Self]:
        # Existing Layer.make owns the cold factory; each build creates a fresh store.
        var result = Layer[I, E, Self].make[
            _LayerFactory, _LayerFactory.build[I, E, on_memory], on_memory
        ](_LayerFactory(capacity, controls.try_clone()), controls)
        return result^
