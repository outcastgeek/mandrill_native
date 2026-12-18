"""Typed reusable descriptions; optimistic commit and observed-cell retry."""
from std.atomic import Ordering
from std.utils.lock import BlockingScopedLock, BlockingSpinLock
from std.utils import Variant
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..core.outcome import (
    Outcome,
    FailureReason,
    Refusal,
    Defect,
    LibraryDefect,
    PrimaryOutcome,
)
from ..core.computation import Effect, EffectConstruction, Exit, HasMemory
from ..memory.storage import (
    PreparedMemory,
    MemoryError,
    SharedErasedLease,
    SharedSlot,
    SlotLease,
    Reservation,
)
from ..runtime.poll import PendingOperation, RunContext
from .core import (
    Journal,
    JournalError,
    TransactionDomain,
    ReleaseJournal,
    ObservedJournal,
    _RetryRecord,
    TxRef,
    PreparedTxValue,
)
from ..memory.buffer import PreparedValues
from ..memory.cleanup import PreparedCleanupConfig
from ..scope.shared import SharedScope
from ..scope.owner import ResourceValue
from ..scope.resource import ResourceBinding
from ..scope.acquisition import _acquire_effect_in_scope_shared_with_storage


@fieldwise_init
struct _ExpectedDecision[E: Movable & Deinitable](Movable):
    var error: Self.E

    def take(deinit self) -> Self.E:
        return self.error^


struct TransactionFailure[E: Movable & Deinitable](Movable):
    """An owned expected failure or non-success journal decision from bind."""

    var _unsafe_arm: Variant[_ExpectedDecision[Self.E], JournalError]

    @staticmethod
    def failed(var error: Self.E) -> Self:
        return Self(
            unsafe_arm=Variant[_ExpectedDecision[Self.E], JournalError](
                _ExpectedDecision[Self.E](error^)
            )
        )

    @staticmethod
    def invalid(var error: JournalError) -> Self:
        return Self(
            unsafe_arm=Variant[_ExpectedDecision[Self.E], JournalError](error^)
        )

    @staticmethod
    def retry() -> Self:
        return Self.invalid(JournalError(JournalError.Retry, None))

    @staticmethod
    def conflict() -> Self:
        return Self.invalid(JournalError(JournalError.Conflict, None))

    def __init__(
        out self,
        *,
        var unsafe_arm: Variant[_ExpectedDecision[Self.E], JournalError],
    ):
        self._unsafe_arm = unsafe_arm^

    def into_outcome[
        A: Movable & Deinitable
    ](deinit self) raises JournalError -> Outcome[A, Self.E]:
        if self._unsafe_arm.isa[JournalError]():
            raise self._unsafe_arm^.unwrap[JournalError]()
        var expected = self._unsafe_arm^.unwrap[_ExpectedDecision[Self.E]]()
        return Outcome[A, Self.E].failure(expected^.take())


struct TransactionContext[E: Movable & Deinitable, origin: MutOrigin](Movable):
    """Borrow one journal attempt; only typed Transactions can be bound."""

    var _journal: Pointer[Journal, Self.origin]

    def __init__(out self, ref[Self.origin] journal: Journal):
        self._journal = Pointer(to=journal)

    def checkpoint(self) raises TransactionFailure[Self.E]:
        try:
            self._journal[].checkpoint()
        except error:
            raise TransactionFailure[Self.E].invalid(error^)

    def bind[
        A: Movable & Deinitable
    ](mut self, program: Transaction[A, Self.E]) raises TransactionFailure[
        Self.E
    ] -> A:
        self.checkpoint()
        var outcome: Outcome[A, Self.E]
        try:
            outcome = program.evaluate(self._journal[])
        except error:
            raise TransactionFailure[Self.E].invalid(error^)
        try:
            return outcome^.take()
        except error:
            raise TransactionFailure[Self.E].failed(error^)


@fieldwise_init
struct TransactionPolicyError(ImplicitlyCopyable, Writable):
    def write_to(self, mut writer: Some[Writer]):
        writer.write("conflict retries must be positive")


struct TransactionPolicy(ImplicitlyCopyable):
    """Positive caller-selected retries, including the full native UInt range.
    """

    var max_conflicts: UInt

    def __init__(out self, max_conflicts: Int) raises TransactionPolicyError:
        if max_conflicts <= 0:
            raise TransactionPolicyError()
        self.max_conflicts = UInt(max_conflicts)

    def __init__(out self, max_conflicts: UInt) raises TransactionPolicyError:
        if max_conflicts == 0:
            raise TransactionPolicyError()
        self.max_conflicts = max_conflicts

    @staticmethod
    def new(max_conflicts: Int) raises TransactionPolicyError -> Self:
        return Self(max_conflicts)

    @staticmethod
    def new(max_conflicts: UInt) raises TransactionPolicyError -> Self:
        return Self(max_conflicts)


trait TransactionBody(Deinitable, Movable):
    """A synchronous native body, restricted to one borrowed journal attempt."""

    comptime A: Movable & Deinitable
    comptime E: Movable & Deinitable

    def evaluate[
        origin: MutOrigin
    ](
        self,
        mut context: TransactionContext[Self.E, origin],
    ) raises TransactionFailure[Self.E] -> Self.A:
        ...


@fieldwise_init
struct _TransactionMarker[code: Int](ImplicitlyCopyable):
    pass


struct TransactionError[E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture, Writable
):
    comptime Domain = 0
    comptime MixedDomain = JournalError.MixedDomain
    comptime MissingCell = 10
    comptime WrongValueType = 11
    comptime VersionExhausted = JournalError.VersionExhausted
    comptime ConflictLimit = 6
    comptime RetryWithoutReads = 7
    comptime Cancelled = 9
    comptime Memory = JournalError.Memory
    comptime Case = Variant[
        _ExpectedDecision[Self.E],
        _TransactionMarker[1],
        _TransactionMarker[10],
        _TransactionMarker[11],
        _TransactionMarker[3],
        _TransactionMarker[6],
        _TransactionMarker[7],
        _TransactionMarker[9],
        MemoryError,
    ]
    var code: Int
    var domain: Optional[Self.E]
    var memory: Optional[MemoryError]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()

    def __init__(out self, *, var value: Self.Case):
        self.domain = None
        self.memory = None
        if value.isa[_ExpectedDecision[Self.E]]():
            self.code = Self.Domain
            self.domain = Optional[Self.E](
                value=value^.unwrap[_ExpectedDecision[Self.E]]().take()
            )
        elif value.isa[MemoryError]():
            self.code = Self.Memory
            self.memory = value^.unwrap[MemoryError]()
        elif value.isa[_TransactionMarker[1]]():
            self.code = Self.MixedDomain
        elif value.isa[_TransactionMarker[10]]():
            self.code = Self.MissingCell
        elif value.isa[_TransactionMarker[11]]():
            self.code = Self.WrongValueType
        elif value.isa[_TransactionMarker[3]]():
            self.code = Self.VersionExhausted
        elif value.isa[_TransactionMarker[6]]():
            self.code = Self.ConflictLimit
        elif value.isa[_TransactionMarker[7]]():
            self.code = Self.RetryWithoutReads
        else:
            self.code = Self.Cancelled

    @staticmethod
    def failed(var error: Self.E) -> Self:
        return Self(value=Self.Case(_ExpectedDecision[Self.E](error^)))

    @staticmethod
    def refused(var error: MemoryError) -> Self:
        return Self(value=Self.Case(error^))

    @staticmethod
    def mixed_domain() -> Self:
        return Self(value=Self.Case(_TransactionMarker[1]()))

    @staticmethod
    def missing_cell() -> Self:
        return Self(value=Self.Case(_TransactionMarker[10]()))

    @staticmethod
    def wrong_value_type() -> Self:
        return Self(value=Self.Case(_TransactionMarker[11]()))

    @staticmethod
    def version_exhausted() -> Self:
        return Self(value=Self.Case(_TransactionMarker[3]()))

    @staticmethod
    def conflict_limit() -> Self:
        return Self(value=Self.Case(_TransactionMarker[6]()))

    @staticmethod
    def retry_without_reads() -> Self:
        return Self(value=Self.Case(_TransactionMarker[7]()))

    @staticmethod
    def cancelled() -> Self:
        return Self(value=Self.Case(_TransactionMarker[9]()))

    @staticmethod
    def invalid(var error: JournalError) raises Defect -> Self:
        if error.code == JournalError.MixedDomain:
            return .mixed_domain()
        if error.code == Self.MissingCell:
            return .missing_cell()
        if error.code == Self.WrongValueType:
            return .wrong_value_type()
        if error.code == JournalError.VersionExhausted:
            return .version_exhausted()
        if error.code == JournalError.Conflict:
            return .conflict_limit()
        if error.code == JournalError.Cancelled:
            return .cancelled()
        if error.code == JournalError.Memory and error.memory:
            return .refused(error.memory.take())
        # Retry is a control decision, never an invalid transaction error.
        # An unsupported tag or absent memory cause is a library protocol defect.
        raise Defect.library(LibraryDefect.MissingInterpreterOutcome)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("transaction error ", self.code)


@fieldwise_init
struct _Body[C: Movable & Deinitable](Movable):
    var capture: Self.C


@fieldwise_init
struct Transaction[A: Movable & Deinitable, E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    """An admitted pure journal program; Effect/Future results are not bindable.
    """

    var _unsafe_owner: SharedErasedLease
    var _unsafe_evaluate: def(
        Pointer[UInt8, MutUnsafeUntrackedOrigin], mut Journal
    ) thin raises JournalError -> Outcome[Self.A, Self.E]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()

    @staticmethod
    def from_body[
        C: Movable & Deinitable,
        body: def(C, mut Journal) thin raises JournalError -> Outcome[
            Self.A, Self.E
        ],
    ](var capture: C, construction: PreparedMemory,) raises MemoryError -> Self:
        require_owned_capture[C]()
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()
        var owner = (
            construction.reserve[_Body[C]]()
            .initialize(_Body[C](capture^))
            ._unsafe_erase()
            .share()
        )
        return Self(owner^, Self._invoke[C, body])

    @staticmethod
    def _invoke[
        C: Movable & Deinitable,
        body: def(C, mut Journal) thin raises JournalError -> Outcome[
            Self.A, Self.E
        ],
    ](
        pointer: Pointer[UInt8, MutUnsafeUntrackedOrigin],
        mut journal: Journal,
    ) raises JournalError -> Outcome[Self.A, Self.E]:
        return body(pointer.unsafe_bitcast[_Body[C]]()[].capture, journal)

    @staticmethod
    def from_context_body[
        C: TransactionBody
    ](
        var body: C, construction: PreparedMemory
    ) raises MemoryError -> Self where (C.A == Self.A and C.E == Self.E):
        """Recreate a typed context for each evaluation of the retained body."""
        comptime assert (
            C.A == Self.A and C.E == Self.E
        ), "transaction body roles must match"
        return Self.from_body[C, Self._context_body[C]](body^, construction)

    @staticmethod
    def from_body[
        C: TransactionBody
    ](
        var body: C, construction: PreparedMemory
    ) raises MemoryError -> Self where (C.A == Self.A and C.E == Self.E):
        return Self.from_context_body(body^, construction)

    @staticmethod
    def _context_body[
        C: TransactionBody
    ](body: C, mut journal: Journal) raises JournalError -> Outcome[
        Self.A, Self.E
    ] where (C.A == Self.A and C.E == Self.E):
        comptime assert (
            C.A == Self.A and C.E == Self.E
        ), "transaction body roles must match"
        var context = TransactionContext[C.E, origin_of(journal)](journal)
        var result: Outcome[C.A, C.E]
        try:
            result = Outcome[C.A, C.E].success(body.evaluate(context))
        except failure:
            result = failure^.into_outcome[C.A]()
        return rebind_var[Outcome[Self.A, Self.E]](result^)

    def evaluate(
        self, mut journal: Journal
    ) raises JournalError -> Outcome[Self.A, Self.E]:
        var result = self._unsafe_evaluate(
            self._unsafe_owner._unsafe_data(), journal
        )
        _ = self._unsafe_owner._unsafe_data()
        return result^

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._unsafe_owner.try_clone(), self._unsafe_evaluate)

    def atomically[
        R: HasTransactionDomain,
        on_memory: def(MemoryError) thin -> TransactionError[Self.E],
    ](
        self,
        policy: TransactionPolicy,
        mut construction: PreparedMemory,
    ) raises MemoryError -> Effect[Self.A, TransactionError[Self.E], R]:
        return atomically[Self.A, Self.E, R, on_memory](
            self, policy, construction
        )

    def acquire_scoped[
        R: HasTransactionDomain & Deinitable
    ](
        self,
        scope: SharedScope[TransactionError[Self.E]],
        release: Transaction[NoneType, Self.E],
        policy: TransactionPolicy,
        construction: EffectConstruction[TransactionError[Self.E], R],
        cleanup: Optional[
            PreparedCleanupConfig[TransactionError[Self.E]]
        ] = None,
    ) -> Effect[ResourceValue[NoneType], TransactionError[Self.E], R]:
        comptime assert Self.A == NoneType, "scoped transactions acquire unit"
        return _acquire_scoped[Self.E, R](
            rebind[Transaction[NoneType, Self.E]](self),
            scope,
            release,
            policy,
            construction,
            cleanup,
        )

    @staticmethod
    def succeed_with[
        make: def() thin -> Self.A
    ](construction: PreparedMemory) raises MemoryError -> Self:
        return Self.from_body[NoneType, Self._succeed[make]](None, construction)

    @staticmethod
    def _succeed[
        make: def() thin -> Self.A
    ](unused: NoneType, mut journal: Journal) raises JournalError -> Outcome[
        Self.A, Self.E
    ]:
        journal.checkpoint()
        return Outcome[Self.A, Self.E].success(make())

    @staticmethod
    def fail_with[
        make: def() thin -> Self.E
    ](construction: PreparedMemory) raises MemoryError -> Self:
        return Self.from_body[NoneType, Self._fail[make]](None, construction)

    @staticmethod
    def _fail[
        make: def() thin -> Self.E
    ](unused: NoneType, mut journal: Journal) raises JournalError -> Outcome[
        Self.A, Self.E
    ]:
        journal.checkpoint()
        return Outcome[Self.A, Self.E].failure(make())

    @staticmethod
    def retry(construction: PreparedMemory) raises MemoryError -> Self:
        return Self.from_body[NoneType, Self._retry](None, construction)

    @staticmethod
    def _retry(
        unused: NoneType, mut journal: Journal
    ) raises JournalError -> Outcome[Self.A, Self.E]:
        journal.checkpoint()
        raise JournalError(JournalError.Retry, None)

    def map[
        B: Movable & Deinitable, transform: def(var Self.A) thin -> B
    ](
        self,
        construction: PreparedMemory,
    ) raises MemoryError -> Transaction[
        B, Self.E
    ]:
        return Transaction[B, Self.E].from_body[
            Self, Self._mapped[B, transform]
        ](self.try_clone(), construction)

    @staticmethod
    def _mapped[
        B: Movable & Deinitable, transform: def(var Self.A) thin -> B
    ](
        source: Self,
        mut journal: Journal,
    ) raises JournalError -> Outcome[
        B, Self.E
    ]:
        var outcome = source.evaluate(journal)
        try:
            return Outcome[B, Self.E].success(transform(outcome^.take()))
        except error:
            return Outcome[B, Self.E].failure(error^)

    def map_error[
        E2: Movable & Deinitable, transform: def(var Self.E) thin -> E2
    ](
        self,
        construction: PreparedMemory,
    ) raises MemoryError -> Transaction[
        Self.A, E2
    ]:
        return Transaction[Self.A, E2].from_body[
            Self, Self._mapped_error[E2, transform]
        ](self.try_clone(), construction)

    @staticmethod
    def _mapped_error[
        E2: Movable & Deinitable, transform: def(var Self.E) thin -> E2
    ](
        source: Self,
        mut journal: Journal,
    ) raises JournalError -> Outcome[
        Self.A, E2
    ]:
        var outcome = source.evaluate(journal)
        try:
            return Outcome[Self.A, E2].success(outcome^.take())
        except error:
            return Outcome[Self.A, E2].failure(transform(error^))

    def flat_map[
        B: Movable & Deinitable,
        next: def(var Self.A) thin raises JournalError -> Transaction[
            B, Self.E
        ],
    ](
        self,
        construction: PreparedMemory,
    ) raises MemoryError -> Transaction[
        B, Self.E
    ]:
        return Transaction[B, Self.E].from_body[Self, Self._flat[B, next]](
            self.try_clone(), construction
        )

    @staticmethod
    def _flat[
        B: Movable & Deinitable,
        next: def(var Self.A) thin raises JournalError -> Transaction[
            B, Self.E
        ],
    ](
        source: Self,
        mut journal: Journal,
    ) raises JournalError -> Outcome[
        B, Self.E
    ]:
        var outcome = source.evaluate(journal)
        var value: Self.A
        try:
            value = outcome^.take()
        except error:
            return Outcome[B, Self.E].failure(error^)
        var selected = next(value^)
        return selected.evaluate(journal)

    def or_else(
        self, other: Self, construction: PreparedMemory
    ) raises MemoryError -> Self:
        return Self.from_body[Tuple[Self, Self], Self._alternative](
            (self.try_clone(), other.try_clone()), construction
        )

    def map_with[
        C: Movable & Deinitable,
        B: Movable & Deinitable,
        transform: def(C, var Self.A) thin -> B,
    ](
        self,
        var capture: C,
        construction: PreparedMemory,
    ) raises MemoryError -> Transaction[B, Self.E]:
        return Transaction[B, Self.E].from_body[
            Tuple[Self, C], Self._mapped_with[C, B, transform]
        ]((self.try_clone(), capture^), construction)

    @staticmethod
    def _mapped_with[
        C: Movable & Deinitable,
        B: Movable & Deinitable,
        transform: def(C, var Self.A) thin -> B,
    ](
        capture: Tuple[Self, C],
        mut journal: Journal,
    ) raises JournalError -> Outcome[B, Self.E]:
        var result = capture[0].evaluate(journal)
        var value: Self.A
        try:
            value = result^.take()
        except error:
            return .failure(error^)
        return .success(transform(capture[1], value^))

    def map_error_with[
        C: Movable & Deinitable,
        F: Movable & Deinitable,
        transform: def(C, var Self.E) thin -> F,
    ](
        self,
        var capture: C,
        construction: PreparedMemory,
    ) raises MemoryError -> Transaction[Self.A, F]:
        return Transaction[Self.A, F].from_body[
            Tuple[Self, C], Self._mapped_error_with[C, F, transform]
        ]((self.try_clone(), capture^), construction)

    @staticmethod
    def _mapped_error_with[
        C: Movable & Deinitable,
        F: Movable & Deinitable,
        transform: def(C, var Self.E) thin -> F,
    ](
        capture: Tuple[Self, C],
        mut journal: Journal,
    ) raises JournalError -> Outcome[Self.A, F]:
        var result = capture[0].evaluate(journal)
        try:
            return .success(result^.take())
        except error:
            return .failure(transform(capture[1], error^))

    def flat_map_with[
        C: Movable & Deinitable,
        B: Movable & Deinitable,
        next: def(C, var Self.A) thin raises JournalError -> Transaction[
            B, Self.E
        ],
    ](
        self,
        var capture: C,
        construction: PreparedMemory,
    ) raises MemoryError -> Transaction[B, Self.E]:
        return Transaction[B, Self.E].from_body[
            Tuple[Self, C], Self._flat_with[C, B, next]
        ]((self.try_clone(), capture^), construction)

    @staticmethod
    def _flat_with[
        C: Movable & Deinitable,
        B: Movable & Deinitable,
        next: def(C, var Self.A) thin raises JournalError -> Transaction[
            B, Self.E
        ],
    ](
        capture: Tuple[Self, C],
        mut journal: Journal,
    ) raises JournalError -> Outcome[B, Self.E]:
        var result = capture[0].evaluate(journal)
        var value: Self.A
        try:
            value = result^.take()
        except error:
            return .failure(error^)
        var program = next(capture[1], value^)
        return program.evaluate(journal)

    @staticmethod
    def _alternative(
        sources: Tuple[Self, Self], mut journal: Journal
    ) raises JournalError -> Outcome[Self.A, Self.E]:
        var before: Journal
        try:
            before = journal.fork()
        except error:
            raise JournalError(JournalError.Memory, error^)
        try:
            return sources[0].evaluate(journal)
        except first:
            if first.code != JournalError.Retry:
                raise first^
        var observed = journal^
        journal = before^
        observed.clear_writes()
        observed.discard_snapshots()
        try:
            return sources[1].evaluate(journal)
        except second:
            if second.code == JournalError.Retry:
                try:
                    journal.merge(observed)
                except error:
                    raise JournalError(JournalError.Memory, error^)
            raise second^


trait HasTransactionDomain(HasMemory):
    def transaction_domain(ref self) -> ref[self] TransactionDomain:
        ...


@fieldwise_init
struct _AtomicCapture[A: Movable & Deinitable, E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var transaction: Transaction[Self.A, Self.E]
    var policy: TransactionPolicy
    var selected: Optional[TransactionDomain]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()


struct _Atomic[Value: Movable & Deinitable, DomainError: Movable & Deinitable](
    PendingOperation, UnsafeAuditedCapture
):
    comptime A = Self.Value
    comptime Error = TransactionError[Self.DomainError]
    comptime E = FailureReason[Self.Error]
    var _transaction: Optional[Transaction[Self.A, Self.DomainError]]
    var _domain: Optional[TransactionDomain]
    var _journal: Optional[Journal]
    var _observed: Optional[ObservedJournal]
    var _waiter: Optional[SlotLease[_RetryRecord]]
    var _initial: Optional[Self.Error]
    var _policy: TransactionPolicy
    var _conflicts: UInt
    var _interrupted: Bool
    var _done: Bool
    var _reusing: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.DomainError]()

    def __init__(out self, policy: TransactionPolicy):
        self._transaction = None
        self._domain = None
        self._journal = None
        self._observed = None
        self._waiter = None
        self._initial = None
        self._policy = policy
        self._conflicts = 0
        self._interrupted = False
        self._done = False
        self._reusing = False

    def _unlink(mut self):
        if self._domain and self._waiter:
            var state = self._domain.value()._unsafe_state._unsafe_mut_pointer()
            var record = Pointer[_RetryRecord, MutUnsafeUntrackedOrigin](
                unsafe_from_address=Int(
                    Pointer(to=self._waiter.value().value())
                )
            )
            with BlockingScopedLock(state[].gate):
                state[].unlink(record)
                if record[].admitted:
                    state[].retry_waiters -= 1
                    record[].admitted = False
            self._waiter = None
        self._observed = None

    def __deinit__(deinit self):
        self._unlink()
        _ = self._journal^

    def request_interrupt(mut self):
        self._interrupted = True
        self._unlink()

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))

    def settle_driver_loss(mut self) -> Self.E:
        self._unlink()
        self._journal = None
        self._done = True
        return self.driver_lost()

    @staticmethod
    def create[
        R: HasTransactionDomain
    ](capture: _AtomicCapture[Self.A, Self.DomainError], mut env: R) -> Self:
        var operation = Self(capture.policy)
        try:
            # A scoped acquisition and its release must keep the originally
            # selected domain even if the environment exposes another later.
            var domain = (
                capture.selected.value()
                .try_clone() if capture.selected else env.transaction_domain()
                .try_clone()
            )
            operation._transaction = capture.transaction.try_clone()
            operation._domain = domain^
        except error:
            operation._initial = Self.Error.refused(error^)
        return operation^

    def _failed(
        mut self, var error: Self.Error
    ) -> Optional[Exit[Self.A, Self.Error]]:
        self._unlink()
        self._journal = None
        self._done = True
        return Exit[Self.A, Self.Error].failure(Self.E.expected(error^))

    def _invalid(
        mut self, var error: JournalError
    ) -> Optional[Exit[Self.A, Self.Error]]:
        var mapped: Self.Error
        try:
            mapped = Self.Error.invalid(error^)
        except defect:
            self._unlink()
            self._journal = None
            self._done = True
            return Exit[Self.A, Self.Error].failure(Self.E.defected(defect^))
        return self._failed(mapped^)

    def _conflict(mut self) -> Optional[Exit[Self.A, Self.Error]]:
        self._restart()
        if self._conflicts == self._policy.max_conflicts:
            return self._failed(Self.Error.conflict_limit())
        self._conflicts += 1
        return None

    def _restart(mut self):
        if self._reusing and self._journal:
            self._journal.value().recycle()
        else:
            self._journal = None

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Exit[Self.A, Self.Error]]:
        if self._done:
            return None
        if self._initial:
            return self._failed(self._initial.take())
        if context.interrupted() or self._interrupted:
            self._unlink()
            self._journal = None
            self._done = True
            return Exit[Self.A, Self.Error].failure(self.cancelled())
        if self._waiter:
            var state = self._domain.value()._unsafe_state._unsafe_mut_pointer()
            var waiting = Pointer[_RetryRecord, MutUnsafeUntrackedOrigin](
                unsafe_from_address=Int(
                    Pointer(to=self._waiter.value().value())
                )
            )
            var changed: Bool
            with BlockingScopedLock(state[].gate):
                changed = not self._observed.value()._unsafe_each_valid()
                if not changed:
                    if not waiting[].linked:
                        waiting[].next = state[].waiters
                        if state[].waiters:
                            state[].waiters.value()[].previous = waiting
                        state[].waiters = waiting
                        waiting[].linked = True
                        waiting[].notified_epoch = state[].epoch.load[
                            ordering=Ordering.relaxed
                        ]()
                    try:
                        context._arm_wake(waiting[].wake)
                    except error:
                        # Defer destruction/unlink until the gate is released.
                        self._initial = Self.Error.refused(error^)
            if self._initial:
                return self._failed(self._initial.take())
            if not changed:
                return None
            self._unlink()
            self._restart()
            return None
        if not self._journal:
            try:
                self._journal = Journal(self._domain.value())
            except error:
                return self._failed(Self.Error.refused(error^))
        var outcome: Outcome[Self.A, Self.DomainError]
        self._journal.value()._unsafe_context = Pointer[
            RunContext, MutUnsafeUntrackedOrigin
        ](unsafe_from_address=Int(Pointer(to=context)))
        try:
            outcome = self._transaction.value().evaluate(self._journal.value())
        except error:
            self._journal.value()._unsafe_context = None
            if error.code == JournalError.Cancelled:
                self._journal = None
                self._done = True
                return Exit[Self.A, Self.Error].failure(self.cancelled())
            if error.code == JournalError.Conflict:
                return self._conflict()
            if error.code != JournalError.Retry:
                return self._invalid(error^)
            if not self._journal.value().has_reads():
                return self._failed(Self.Error.retry_without_reads())
            try:
                self._observed = self._journal.value().reserve_observed()
            except refusal:
                return self._failed(Self.Error.refused(refusal^))
            # Waiting retains only cell identities and observed versions in a
            # separate retry inventory. Normal journal slots and all payload
            # snapshots return before the retry registration is admitted.
            self._restart()
            try:
                self._waiter = (
                    self._domain.value()
                    .reserve_retry_record()
                    .initialize(
                        _RetryRecord(None, None, False, False, None, 0, False)
                    )
                )
            except refusal:
                return self._failed(Self.Error.refused(refusal^))
            var state = self._domain.value()._unsafe_state._unsafe_mut_pointer()
            var admitted = False
            with BlockingScopedLock(state[].gate):
                if (
                    not state[].prepared
                    or state[].retry_waiters < state[].capacity.retry_waiters
                ):
                    state[].retry_waiters += 1
                    self._waiter.value().value().admitted = True
                    admitted = True
            if not admitted:
                return self._failed(
                    Self.Error.refused(MemoryError(MemoryError.NoSlot))
                )
            # Recheck and register on the next poll; validation under the same
            # commit gate prevents a change-before-registration lost wake.
            return None
        self._journal.value()._unsafe_context = None
        var value: Self.A
        try:
            value = outcome^.take()
        except error:
            return self._failed(Self.Error.failed(error^))
        if context.interrupted() or self._interrupted:
            self._journal = None
            self._done = True
            return Exit[Self.A, Self.Error].failure(self.cancelled())
        try:
            _ = self._journal.value().commit()
        except error:
            if error.code == JournalError.Conflict:
                return self._conflict()
            return self._invalid(error^)
        self._journal = None
        self._done = True
        return Exit[Self.A, Self.Error].success(value^)


def atomically[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasTransactionDomain,
    on_memory: def(MemoryError) thin -> TransactionError[E],
](
    transaction: Transaction[A, E],
    policy: TransactionPolicy,
    mut construction: PreparedMemory,
) raises MemoryError -> Effect[A, TransactionError[E], R]:
    comptime Operation = _Atomic[A, E]
    return Effect[A, TransactionError[E], R].pending_reason[
        _AtomicCapture[A, E], Operation, Operation.create[R], on_memory
    ](_AtomicCapture[A, E](transaction.try_clone(), policy, None), construction)


def atomically_in[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasTransactionDomain,
    on_memory: def(MemoryError) thin -> TransactionError[E],
](
    transaction: Transaction[A, E],
    domain: TransactionDomain,
    policy: TransactionPolicy,
    mut construction: PreparedMemory,
) raises MemoryError -> Effect[A, TransactionError[E], R]:
    """Run the same atomic kernel against an explicitly retained domain."""
    comptime Operation = _Atomic[A, E]
    return Effect[A, TransactionError[E], R].pending_reason[
        _AtomicCapture[A, E], Operation, Operation.create[R], on_memory
    ](
        _AtomicCapture[A, E](
            transaction.try_clone(), policy, domain.try_clone()
        ),
        construction,
    )


@fieldwise_init
struct _ScopedRecipe[
    E: Movable & Deinitable, R: HasTransactionDomain & Deinitable
](Movable, UnsafeAuditedCapture):
    var acquire: Transaction[NoneType, Self.E]
    var release: Transaction[NoneType, Self.E]
    var scope: SharedScope[TransactionError[Self.E]]
    var policy: TransactionPolicy
    var construction: EffectConstruction[TransactionError[Self.E], Self.R]
    var cleanup: Optional[PreparedCleanupConfig[TransactionError[Self.E]]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()
        require_owned_capture[Self.R]()


@fieldwise_init
struct _SelectedRelease[E: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    var domain: TransactionDomain
    var reserved: Optional[ReleaseJournal]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()

    def into_parts(
        deinit self,
    ) -> Tuple[TransactionDomain, Optional[ReleaseJournal]]:
        return self.domain^, self.reserved^


@fieldwise_init
struct _ReleaseCell[E: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    var gate: BlockingSpinLock
    var operation: Optional[_Atomic[NoneType, Self.E]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()


@fieldwise_init
struct _Release[E: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    var cell: SharedSlot[_ReleaseCell[Self.E]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()


def _release_scoped[
    E: Movable & Deinitable
](
    capture: _Release[E],
    var unused: NoneType,
    primary: PrimaryOutcome[TransactionError[E]],
) raises FailureReason[TransactionError[E]] -> _Atomic[NoneType, E]:
    var cell = capture.cell._unsafe_mut_pointer()
    var operation: Optional[_Atomic[NoneType, E]] = None
    with BlockingScopedLock(Pointer(to=cell[].gate)):
        if cell[].operation:
            operation = cell[].operation.take()
    if not operation:
        raise FailureReason[TransactionError[E]].defected(
            Defect.library(LibraryDefect.MissingInterpreterOutcome)
        )
    var ready = operation.take()
    # Acquisition itself advanced the epoch after this branch was reserved.
    # Rebase without admission before its first release attempt.
    if ready._reusing and ready._journal:
        ready._journal.value().recycle()
    return ready^


def _select_release[
    E: Movable & Deinitable, R: HasTransactionDomain & Deinitable
](
    recipe: _ScopedRecipe[E, R],
    mut env: R,
) -> Exit[
    _SelectedRelease[E], TransactionError[E]
]:
    try:
        var domain = env.transaction_domain().try_clone()
        var reserved = domain.reserve_cleanup()
        return .success(_SelectedRelease[E](domain^, reserved^))
    except error:
        return .failure(
            FailureReason[TransactionError[E]].expected(
                TransactionError[E].refused(error^)
            )
        )


def _bind_scoped[
    E: Movable & Deinitable, R: HasTransactionDomain & Deinitable
](
    recipe: _ScopedRecipe[E, R],
    var selected: _SelectedRelease[E],
    mut env: R,
) -> Effect[ResourceValue[NoneType], TransactionError[E], R]:
    comptime Binding = ResourceBinding[
        _Release[E],
        NoneType,
        TransactionError[E],
        R,
        _Atomic[NoneType, E],
        _release_scoped[E],
    ]
    try:
        var domain, reserved = selected^.into_parts()
        var controls = recipe.construction.memory().try_clone()
        var acquire = atomically_in[NoneType, E, R, _transaction_memory[E]](
            recipe.acquire, domain, recipe.policy, controls
        )
        # Even checked aliases and the release operation are prepared before
        # acquisition. The eventual release callback only transfers ownership.
        var release_operation = _Atomic[NoneType, E](recipe.policy)
        release_operation._transaction = recipe.release.try_clone()
        release_operation._domain = domain^
        if reserved:
            release_operation._journal = reserved.value().take()
            release_operation._reusing = True
        var release = _Release[E](
            controls.reserve[_ReleaseCell[E]]()
            .initialize(_ReleaseCell[E](BlockingSpinLock(), release_operation^))
            .share()
        )
        var binding = Binding.new(acquire^, release^, controls)
        # Scope registration and its terminal/cleanup authority are admitted by
        # the canonical resource engine before the acquiring transaction runs.
        var cleanup: Optional[PreparedCleanupConfig[TransactionError[E]]] = None
        if recipe.cleanup:
            cleanup = recipe.cleanup.value().try_clone()
        return _acquire_effect_in_scope_shared_with_storage[
            _Release[E],
            NoneType,
            TransactionError[E],
            R,
            _Atomic[NoneType, E],
            _release_scoped[E],
        ](
            recipe.construction,
            binding._acquire.try_clone_shared(),
            binding._release,
            recipe.scope,
            cleanup^,
        )
    except error:
        return Effect[
            ResourceValue[NoneType], TransactionError[E], R
        ].construction_refused(recipe.construction, error^)


def _transaction_memory[
    E: Movable & Deinitable
](error: MemoryError) -> TransactionError[E]:
    return TransactionError[E].refused(error.copy())


def _acquire_scoped[
    E: Movable & Deinitable, R: HasTransactionDomain & Deinitable
](
    acquire: Transaction[NoneType, E],
    scope: SharedScope[TransactionError[E]],
    release: Transaction[NoneType, E],
    policy: TransactionPolicy,
    construction: EffectConstruction[TransactionError[E], R],
    cleanup: Optional[PreparedCleanupConfig[TransactionError[E]]] = None,
) -> Effect[ResourceValue[NoneType], TransactionError[E], R]:
    comptime Recipe = _ScopedRecipe[E, R]
    try:
        var first_cleanup: Optional[
            PreparedCleanupConfig[TransactionError[E]]
        ] = None
        var next_cleanup: Optional[
            PreparedCleanupConfig[TransactionError[E]]
        ] = None
        if cleanup:
            first_cleanup = cleanup.value().try_clone()
            next_cleanup = cleanup.value().try_clone()
        var recipe = Recipe(
            acquire.try_clone(),
            release.try_clone(),
            scope.try_clone(),
            policy,
            construction.try_clone(),
            first_cleanup^,
        )
        var next = Recipe(
            acquire.try_clone(),
            release.try_clone(),
            scope.try_clone(),
            policy,
            construction.try_clone(),
            next_cleanup^,
        )
        var selected = Effect[
            _SelectedRelease[E], TransactionError[E], R
        ].leaf_reason_with_storage[Recipe, _select_release[E, R]](
            construction, recipe^
        )
        return selected^.flat_map_with_storage[
            Recipe, ResourceValue[NoneType], _bind_scoped[E, R]
        ](construction, next^)
    except error:
        return Effect[
            ResourceValue[NoneType], TransactionError[E], R
        ].construction_refused(construction, error^)


def _read[
    T: Movable & Deinitable, E: Movable & Deinitable
](
    reference: TxRef[T],
    mut journal: Journal,
) raises JournalError -> Outcome[
    PreparedTxValue[T], E
]:
    return Outcome[PreparedTxValue[T], E].success(reference.read(journal))


def read[
    T: Movable & Deinitable, E: Movable & Deinitable
](
    reference: TxRef[T],
    construction: PreparedMemory,
) raises MemoryError -> Transaction[PreparedTxValue[T], E]:
    return Transaction[PreparedTxValue[T], E].from_body[TxRef[T], _read[T, E]](
        reference.try_clone(), construction
    )


def _write[
    T: Movable & Deinitable, E: Movable & Deinitable
](
    capture: Tuple[TxRef[T], PreparedTxValue[T]],
    mut journal: Journal,
) raises JournalError -> Outcome[NoneType, E]:
    capture[0].write_prepared(journal, capture[1])
    return Outcome[NoneType, E].success(None)


def write[
    T: Movable & Deinitable, E: Movable & Deinitable
](
    reference: TxRef[T],
    value: PreparedTxValue[T],
    construction: PreparedMemory,
) raises MemoryError -> Transaction[NoneType, E]:
    return Transaction[NoneType, E].from_body[
        Tuple[TxRef[T], PreparedTxValue[T]], _write[T, E]
    ]((reference.try_clone(), value.try_clone()), construction)


def _update[
    T: Movable & Deinitable,
    B: Movable & Deinitable,
    E: Movable & Deinitable,
    transform: def(T) thin -> Outcome[Tuple[T, B], E],
](
    reference: TxRef[T],
    mut journal: Journal,
) raises JournalError -> Outcome[
    B, E
]:
    # Reserve the journal visit, write capacity and replacement payload before
    # invoking the application update, matching PreparedTxRef::update.
    var visit = journal._unsafe_visit(reference)
    var fresh = not Bool(visit[].staged)
    journal._admit_write(fresh)
    var replacement: Reservation[T]
    try:
        replacement = reference._unsafe_values.reserve[T]()
    except error:
        raise JournalError(JournalError.Memory, error^)
    var current = reference.read(journal)
    var decision = transform(current.value())
    var next: T
    var output: B
    try:
        next, output = decision^.take()
    except error:
        return Outcome[B, E].failure(error^)
    visit[].staged = replacement^.initialize(next^).share()
    journal._unsafe_writes += Int(fresh)
    return Outcome[B, E].success(output^)


def update[
    T: Movable & Deinitable,
    B: Movable & Deinitable,
    E: Movable & Deinitable,
    transform: def(T) thin -> Outcome[Tuple[T, B], E],
](
    reference: TxRef[T],
    construction: PreparedMemory,
) raises MemoryError -> Transaction[B, E]:
    """Read, compute a typed next value/output, and stage in the same journal.
    """
    return Transaction[B, E].from_body[TxRef[T], _update[T, B, E, transform]](
        reference.try_clone(), construction
    )


def _for_each[
    T: Movable & Deinitable,
    E: Movable & Deinitable,
    C: Movable & Deinitable,
    items: def(C) thin raises JournalError -> PreparedValues[T],
    body: def(C, var T) thin raises JournalError -> Transaction[NoneType, E],
](
    capture: C,
    mut journal: Journal,
) raises JournalError -> Outcome[
    NoneType, E
]:
    journal.checkpoint()
    var inputs = items(capture)
    while case .some(var item) = inputs.pop_front():
        journal.checkpoint()
        var program = body(capture, item^)
        var decision = program.evaluate(journal)
        try:
            decision^.take()
        except error:
            return Outcome[NoneType, E].failure(error^)
    return Outcome[NoneType, E].success(None)


def for_each[
    T: Movable & Deinitable,
    E: Movable & Deinitable,
    C: Movable & Deinitable,
    items: def(C) thin raises JournalError -> PreparedValues[T],
    body: def(C, var T) thin raises JournalError -> Transaction[NoneType, E],
](
    var capture: C,
    construction: PreparedMemory,
) raises MemoryError -> Transaction[NoneType, E]:
    """Rebuild owned inputs on each attempt; stop at the first failure or retry.
    """
    return Transaction[NoneType, E].from_body[
        C, _for_each[T, E, C, items, body]
    ](capture^, construction)
