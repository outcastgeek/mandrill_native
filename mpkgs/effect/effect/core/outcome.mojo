"""Move-only terminal outcomes with exactly one initialized arm.

Unlike Rust's internal Exit, the public runner returns only A or E. Runner
policies must classify runtime exits into E before constructing this type.
"""

from std.utils import Variant
from .capture import UnsafeAuditedCapture, require_owned_capture
from .defect import (
    Defect,
    DefectKind,
    DefectKindTag,
    LibraryDefect,
    LibraryDefectCode,
    Utf8Diagnostic,
    PanicMessageOverflow,
    PreparedPanicConfig,
    PreparedPanicDemand,
    PreparedPanicPool,
    PreparedPanicReservation,
    PreparedUtf8DiagnosticPool,
    PreparedUtf8DiagnosticReservation,
)


@fieldwise_init
struct _Success[A: Movable](
    Deinitable where conforms_to(
        A, Deinitable
    ) else "consume linear _Success payload via take()",
    Movable,
):
    var value: Self.A

    @inline(.always)
    def take(deinit self) -> Self.A:
        return self.value^


@fieldwise_init
struct _Failure[E: Movable](
    Deinitable where conforms_to(
        E, Deinitable
    ) else "consume linear _Failure error via take()",
    Movable,
):
    var error: Self.E

    @inline(.always)
    def take(deinit self) -> Self.E:
        return self.error^


struct Outcome[A: Movable, E: Movable](
    Deinitable where conforms_to(A, Deinitable)
    and conforms_to(
        E, Deinitable
    ) else "Outcome holds a linear payload; consume it via take(), map(), or map_error()",
    Movable,
    UnsafeAuditedCapture,
):
    """Own one successful value or one typed failure; never implicitly copy.

    Construction and observation require no environment or allocation. Payload
    storage is inline. `take` consumes the outcome and transfers its active
    payload exactly once, returning A or raising the original E.
    """

    var _arm: Variant[_Success[Self.A], _Failure[Self.E]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        # SAFETY: Closed arm storage owns A or E; audit both possible application payloads.
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()

    @inline(.always)
    def __init__(out self, var value: _Success[Self.A]):
        self._arm = Variant[_Success[Self.A], _Failure[Self.E]](value^)

    @inline(.always)
    def __init__(out self, var error: _Failure[Self.E]):
        self._arm = Variant[_Success[Self.A], _Failure[Self.E]](error^)

    @staticmethod
    @inline(.always)
    def success(var value: Self.A) -> Self:
        """Transfer a successful payload into an inline active success arm."""
        return Self(_Success[Self.A](value^))

    @staticmethod
    @inline(.always)
    def failure(var error: Self.E) -> Self:
        """Transfer a failed payload into an inline active failure arm."""
        return Self(_Failure[Self.E](error^))

    @inline(.always)
    def is_success(self) -> Bool:
        """Whether the success arm is initialized."""
        return self._arm.isa[_Success[Self.A]]()

    @inline(.always)
    def is_failure(self) -> Bool:
        """Whether the failure arm is initialized."""
        return self._arm.isa[_Failure[Self.E]]()

    def visit[
        B: Movable, FS: def(Self.A) -> B, FE: def(Self.E) -> B
    ](self, success: FS, failure: FE) -> B:
        """Borrow the active arm without copying or consuming either payload."""
        if self.is_success():
            return success(self._arm[_Success[Self.A]].value)
        return failure(self._arm[_Failure[Self.E]].error)

    def take(deinit self) raises Self.E -> Self.A:
        """Consume the active arm, returning A or raising the original E."""
        if self.is_success():
            var arm = self._arm^.unwrap[_Success[Self.A]]()
            return arm^.take()
        var arm = self._arm^.unwrap[_Failure[Self.E]]()
        raise arm^.take()

    def map[
        B: Movable, F: def(var Self.A) -> B
    ](deinit self, transform: F) -> Outcome[B, Self.E]:
        """Consume success through transform; transfer failure unchanged."""
        try:
            return Outcome[B, Self.E].success(transform(self^.take()))
        except error:
            return Outcome[B, Self.E].failure(error^)

    def map_error[
        E2: Movable, F: def(var Self.E) -> E2
    ](deinit self, transform: F) -> Outcome[Self.A, E2]:
        """Consume failure through transform; transfer success unchanged."""
        try:
            return Outcome[Self.A, E2].success(self^.take())
        except error:
            return Outcome[Self.A, E2].failure(transform(error^))


struct Refusal(Movable, UnsafeAuditedCapture):
    """Admission facts and optional ownership of the unchanged rejected source.
    """

    var requested_bytes: Int
    var available_bytes: Int
    var alignment: Int
    var code: Int
    var resource: Int
    var control: Bool
    var key: UInt64
    var region: UInt64
    var _unsafe_source: Optional[SharedErasedLease]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass  # Constructor-paired initialized source owners, never borrowed data.

    def __init__(
        out self,
        requested_bytes: Int,
        available_bytes: Int,
        alignment: Int,
        code: Int = 0,
    ):
        self.requested_bytes = requested_bytes
        self.available_bytes = available_bytes
        self.alignment = alignment
        self.code = code
        self.resource = 0
        self.control = False
        self.key = 0
        self.region = 0
        self._unsafe_source = None

    @staticmethod
    def from_memory(error: MemoryError, alignment: Int = 0) -> Self:
        var result = Self(
            error.requested, error.available, alignment, error.code
        )
        result.resource = error.resource
        result.control = error.control
        result.key = error.key
        result.region = error.region
        return result^

    def memory_error(self) -> MemoryError:
        return MemoryError(
            self.code,
            self.requested_bytes,
            self.available_bytes,
            resource=self.resource,
            control=self.control,
            key=self.key,
            region=self.region,
        )

    @staticmethod
    def with_source_cause(
        requested_bytes: Int,
        available_bytes: Int,
        alignment: Int,
        code: Int = 0,
        *,
        var unsafe_source: ErasedLease,
    ) -> Self:
        """Unsafe: source owns the complete audited, immutable rejected exit.

        Its constructor-paired destructor remains attached to the existing cell.
        Sharing transfers its counted ownership without admitting another cell.
        """
        var result = Self(requested_bytes, available_bytes, alignment, code)
        result._unsafe_source = unsafe_source^.share()
        return result^

    def has_source_cause(self) -> Bool:
        return Bool(self._unsafe_source)

    def try_clone(self) raises MemoryError -> Self:
        var result = Self(
            self.requested_bytes,
            self.available_bytes,
            self.alignment,
            self.code,
        )
        result.resource = self.resource
        result.control = self.control
        result.key = self.key
        result.region = self.region
        if self._unsafe_source:
            result._unsafe_source = self._unsafe_source.value().try_clone()
        return result^

    def take_source_cause(deinit self) -> Optional[SharedErasedLease]:
        """Transfer the unchanged source custody without reclassifying it."""
        return self._unsafe_source^


@fieldwise_init
struct ProviderFailure(ImplicitlyCopyable, Movable):
    """Unavailable or closed provider identified without allocating a message.
    """

    var provider: Int
    var code: Int


@fieldwise_init
struct Interrupted(ImplicitlyCopyable, Movable):
    """Execution stopped by an interruption request."""

    pass


@fieldwise_init
struct Succeeded(ImplicitlyCopyable, Movable):
    """Primary execution succeeded before cleanup."""

    pass


struct PrimaryOutcome[E: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    """Original body outcome, including unclassified runtime failure facts."""

    var _arm: Variant[
        Succeeded,
        _Failure[Self.E],
        Defect,
        Interrupted,
        Refusal,
        ProviderFailure,
    ]

    def _take_arm(
        deinit self,
    ) -> Variant[
        Succeeded,
        _Failure[Self.E],
        Defect,
        Interrupted,
        Refusal,
        ProviderFailure,
    ]:
        return self._arm^

    @staticmethod
    @inline(.always)
    def audit_capture():
        # Other arms own audited runtime diagnostics or unchanged source custody.
        Defect.audit_capture()
        require_owned_capture[Self.E]()

    def __init__[T: Movable](out self, var arm: T):
        self._arm = Variant[
            Succeeded,
            _Failure[Self.E],
            Defect,
            Interrupted,
            Refusal,
            ProviderFailure,
        ](arm^)

    @staticmethod
    @inline(.always)
    def succeeded() -> Self:
        return Self(Succeeded())

    @staticmethod
    @inline(.always)
    def failed(var error: Self.E) -> Self:
        return Self(_Failure[Self.E](error^))

    @staticmethod
    @inline(.always)
    def defected(var defect: Defect) -> Self:
        return Self(defect^)

    @staticmethod
    @inline(.always)
    def interrupted() -> Self:
        return Self(Interrupted())

    @staticmethod
    @inline(.always)
    def refused(var reason: Refusal) -> Self:
        return Self(reason^)

    @staticmethod
    @inline(.always)
    def provider_failed(reason: ProviderFailure) -> Self:
        return Self(reason)

    @inline(.always)
    def is_success(self) -> Bool:
        return self._arm.isa[Succeeded]()

    def try_clone_with[
        E2: Movable & Deinitable, F: def(Self.E) raises MemoryError -> E2
    ](self, cloner: F,) raises MemoryError -> PrimaryOutcome[E2]:
        """Copy ownership through a fallible payload cloner, preserving channels.
        """
        if self._arm.isa[Succeeded]():
            return PrimaryOutcome[E2].succeeded()
        if self._arm.isa[_Failure[Self.E]]():
            return PrimaryOutcome[E2].failed(
                cloner(self._arm[_Failure[Self.E]].error)
            )
        if self._arm.isa[Defect]():
            return PrimaryOutcome[E2].defected(self._arm[Defect].try_clone())
        if self._arm.isa[Interrupted]():
            return PrimaryOutcome[E2].interrupted()
        if self._arm.isa[Refusal]():
            return PrimaryOutcome[E2].refused(self._arm[Refusal].try_clone())
        return PrimaryOutcome[E2].provider_failed(self._arm[ProviderFailure])

    def is_failure(self) -> Bool:
        return self._arm.isa[_Failure[Self.E]]()

    def is_defect(self) -> Bool:
        return self._arm.isa[Defect]()

    def is_interrupted(self) -> Bool:
        return self._arm.isa[Interrupted]()

    def visit[
        B: Movable,
        FS: def() -> B,
        FE: def(Self.E) -> B,
        FD: def(Defect) -> B,
        FI: def() -> B,
        FR: def(Refusal) -> B,
        FP: def(ProviderFailure) -> B,
    ](
        self,
        succeeded: FS,
        failed: FE,
        defected: FD,
        interrupted: FI,
        refused: FR,
        provider_failed: FP,
    ) -> B:
        """Borrow one complete primary channel without error classification."""
        if self._arm.isa[Succeeded]():
            return succeeded()
        if self._arm.isa[_Failure[Self.E]]():
            return failed(self._arm[_Failure[Self.E]].error)
        if self._arm.isa[Defect]():
            return defected(self._arm[Defect])
        if self._arm.isa[Interrupted]():
            return interrupted()
        if self._arm.isa[Refusal]():
            return refused(self._arm[Refusal])
        return provider_failed(self._arm[ProviderFailure])

    def map_error[
        E2: Movable & Deinitable, transform: def(var Self.E) thin -> E2
    ](deinit self) -> PrimaryOutcome[E2]:
        if self._arm.isa[Succeeded]():
            return PrimaryOutcome[E2].succeeded()
        if self._arm.isa[_Failure[Self.E]]():
            var arm = self._arm^.unwrap[_Failure[Self.E]]()
            return PrimaryOutcome[E2].failed(transform(arm^.take()))
        if self._arm.isa[Defect]():
            return PrimaryOutcome[E2].defected(self._arm^.unwrap[Defect]())
        if self._arm.isa[Interrupted]():
            return PrimaryOutcome[E2].interrupted()
        if self._arm.isa[Refusal]():
            return PrimaryOutcome[E2].refused(self._arm^.unwrap[Refusal]())
        return PrimaryOutcome[E2].provider_failed(
            self._arm^.unwrap[ProviderFailure]()
        )

    def map_error_with[
        E2: Movable & Deinitable, F: def(var Self.E) -> E2
    ](deinit self, transform: F) -> PrimaryOutcome[E2]:
        if self._arm.isa[Succeeded]():
            return PrimaryOutcome[E2].succeeded()
        if self._arm.isa[_Failure[Self.E]]():
            var arm = self._arm^.unwrap[_Failure[Self.E]]()
            return PrimaryOutcome[E2].failed(transform(arm^.take()))
        if self._arm.isa[Defect]():
            return PrimaryOutcome[E2].defected(self._arm^.unwrap[Defect]())
        if self._arm.isa[Interrupted]():
            return PrimaryOutcome[E2].interrupted()
        if self._arm.isa[Refusal]():
            return PrimaryOutcome[E2].refused(self._arm^.unwrap[Refusal]())
        return PrimaryOutcome[E2].provider_failed(
            self._arm^.unwrap[ProviderFailure]()
        )

    def into_cleanup(deinit self) -> Optional[CleanupFailure[Self.E]]:
        """Flatten a nested cleanup primary; success contributes no error."""
        if self._arm.isa[Succeeded]():
            return None
        if self._arm.isa[_Failure[Self.E]]():
            var arm = self._arm^.unwrap[_Failure[Self.E]]()
            return CleanupFailure[Self.E].failure(arm^.take())
        if self._arm.isa[Defect]():
            return CleanupFailure[Self.E].defect(self._arm^.unwrap[Defect]())
        if self._arm.isa[Interrupted]():
            return CleanupFailure[Self.E].interrupted()
        if self._arm.isa[Refusal]():
            return CleanupFailure[Self.E].refused(self._arm^.unwrap[Refusal]())
        return CleanupFailure[Self.E].provider_failed(
            self._arm^.unwrap[ProviderFailure]()
        )

    def into_reason(deinit self) -> Optional[FailureReason[Self.E]]:
        if self._arm.isa[Succeeded]():
            return None
        if self._arm.isa[_Failure[Self.E]]():
            var arm = self._arm^.unwrap[_Failure[Self.E]]()
            return FailureReason[Self.E].expected(arm^.take())
        if self._arm.isa[Defect]():
            return FailureReason[Self.E].defected(self._arm^.unwrap[Defect]())
        if self._arm.isa[Interrupted]():
            return FailureReason[Self.E].interrupted()
        if self._arm.isa[Refusal]():
            return FailureReason[Self.E].refused(self._arm^.unwrap[Refusal]())
        return FailureReason[Self.E].provider_failed(
            self._arm^.unwrap[ProviderFailure]()
        )

    def fold[
        B: Movable,
        FS: def() -> B,
        FE: def(var Self.E) -> B,
        FD: def(var Defect) -> B,
        FI: def() -> B,
        FR: def(var Refusal) -> B,
        FP: def(ProviderFailure) -> B,
    ](
        deinit self,
        succeeded: FS,
        failed: FE,
        defected: FD,
        interrupted: FI,
        refused: FR,
        provider_failed: FP,
    ) -> B:
        if self._arm.isa[Succeeded]():
            return succeeded()
        if self._arm.isa[_Failure[Self.E]]():
            var arm = self._arm^.unwrap[_Failure[Self.E]]()
            return failed(arm^.take())
        if self._arm.isa[Defect]():
            return defected(self._arm^.unwrap[Defect]())
        if self._arm.isa[Interrupted]():
            return interrupted()
        if self._arm.isa[Refusal]():
            return refused(self._arm^.unwrap[Refusal]())
        return provider_failed(self._arm^.unwrap[ProviderFailure]())


struct CleanupFailure[E: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    """One release failure, retaining expected and runtime channels separately.
    """

    var _arm: Variant[
        _Failure[Self.E], Defect, Interrupted, Refusal, ProviderFailure
    ]

    def _take_arm(
        deinit self,
    ) -> Variant[
        _Failure[Self.E], Defect, Interrupted, Refusal, ProviderFailure
    ]:
        return self._arm^

    @staticmethod
    @inline(.always)
    def audit_capture():
        # Other arms own audited runtime diagnostics or unchanged source custody.
        Defect.audit_capture()
        require_owned_capture[Self.E]()

    @inline(.always)
    def __init__[T: Movable](out self, var arm: T):
        self._arm = Variant[
            _Failure[Self.E], Defect, Interrupted, Refusal, ProviderFailure
        ](arm^)

    @staticmethod
    @inline(.always)
    def failure(var error: Self.E) -> Self:
        return Self(_Failure[Self.E](error^))

    @staticmethod
    @inline(.always)
    def defect(var reason: Defect) -> Self:
        return Self(reason^)

    @staticmethod
    @inline(.always)
    def interrupted() -> Self:
        return Self(Interrupted())

    @staticmethod
    @inline(.always)
    def refused(var reason: Refusal) -> Self:
        return Self(reason^)

    @staticmethod
    @inline(.always)
    def provider_failed(reason: ProviderFailure) -> Self:
        return Self(reason)

    @inline(.always)
    def is_failure(self) -> Bool:
        return self._arm.isa[_Failure[Self.E]]()

    def try_clone_with[
        E2: Movable & Deinitable, F: def(Self.E) raises MemoryError -> E2
    ](self, cloner: F,) raises MemoryError -> CleanupFailure[E2]:
        if self._arm.isa[_Failure[Self.E]]():
            return CleanupFailure[E2].failure(
                cloner(self._arm[_Failure[Self.E]].error)
            )
        if self._arm.isa[Defect]():
            return CleanupFailure[E2].defect(self._arm[Defect].try_clone())
        if self._arm.isa[Interrupted]():
            return CleanupFailure[E2].interrupted()
        if self._arm.isa[Refusal]():
            return CleanupFailure[E2].refused(self._arm[Refusal].try_clone())
        return CleanupFailure[E2].provider_failed(self._arm[ProviderFailure])

    def visit[
        B: Movable,
        FE: def(Self.E) -> B,
        FD: def(Defect) -> B,
        FI: def() -> B,
        FR: def(Refusal) -> B,
        FP: def(ProviderFailure) -> B,
    ](
        self,
        failed: FE,
        defected: FD,
        interrupted: FI,
        refused: FR,
        provider_failed: FP,
    ) -> B:
        if self._arm.isa[_Failure[Self.E]]():
            return failed(self._arm[_Failure[Self.E]].error)
        if self._arm.isa[Defect]():
            return defected(self._arm[Defect])
        if self._arm.isa[Interrupted]():
            return interrupted()
        if self._arm.isa[Refusal]():
            return refused(self._arm[Refusal])
        return provider_failed(self._arm[ProviderFailure])

    def map_error[
        E2: Movable & Deinitable, transform: def(var Self.E) thin -> E2
    ](deinit self) -> CleanupFailure[E2]:
        if self._arm.isa[_Failure[Self.E]]():
            var arm = self._arm^.unwrap[_Failure[Self.E]]()
            return CleanupFailure[E2].failure(transform(arm^.take()))
        if self._arm.isa[Defect]():
            return CleanupFailure[E2].defect(self._arm^.unwrap[Defect]())
        if self._arm.isa[Interrupted]():
            return CleanupFailure[E2].interrupted()
        if self._arm.isa[Refusal]():
            return CleanupFailure[E2].refused(self._arm^.unwrap[Refusal]())
        return CleanupFailure[E2].provider_failed(
            self._arm^.unwrap[ProviderFailure]()
        )

    def map_error_with[
        E2: Movable & Deinitable, F: def(var Self.E) -> E2
    ](deinit self, transform: F) -> CleanupFailure[E2]:
        if self._arm.isa[_Failure[Self.E]]():
            var arm = self._arm^.unwrap[_Failure[Self.E]]()
            return CleanupFailure[E2].failure(transform(arm^.take()))
        if self._arm.isa[Defect]():
            return CleanupFailure[E2].defect(self._arm^.unwrap[Defect]())
        if self._arm.isa[Interrupted]():
            return CleanupFailure[E2].interrupted()
        if self._arm.isa[Refusal]():
            return CleanupFailure[E2].refused(self._arm^.unwrap[Refusal]())
        return CleanupFailure[E2].provider_failed(
            self._arm^.unwrap[ProviderFailure]()
        )

    def into_reason(deinit self) -> FailureReason[Self.E]:
        if self._arm.isa[_Failure[Self.E]]():
            var arm = self._arm^.unwrap[_Failure[Self.E]]()
            return FailureReason[Self.E].expected(arm^.take())
        if self._arm.isa[Defect]():
            return FailureReason[Self.E].defected(self._arm^.unwrap[Defect]())
        if self._arm.isa[Interrupted]():
            return FailureReason[Self.E].interrupted()
        if self._arm.isa[Refusal]():
            return FailureReason[Self.E].refused(self._arm^.unwrap[Refusal]())
        return FailureReason[Self.E].provider_failed(
            self._arm^.unwrap[ProviderFailure]()
        )

    def fold[
        B: Movable,
        FE: def(var Self.E) -> B,
        FD: def(var Defect) -> B,
        FI: def() -> B,
        FR: def(var Refusal) -> B,
        FP: def(ProviderFailure) -> B,
    ](
        deinit self,
        failed: FE,
        defected: FD,
        interrupted: FI,
        refused: FR,
        provider_failed: FP,
    ) -> B:
        if self._arm.isa[_Failure[Self.E]]():
            var arm = self._arm^.unwrap[_Failure[Self.E]]()
            return failed(arm^.take())
        if self._arm.isa[Defect]():
            return defected(self._arm^.unwrap[Defect]())
        if self._arm.isa[Interrupted]():
            return interrupted()
        if self._arm.isa[Refusal]():
            return refused(self._arm^.unwrap[Refusal]())
        return provider_failed(self._arm^.unwrap[ProviderFailure]())


from ..memory.storage import (
    PreparedMemory,
    MemoryError,
    Reservation,
    SlotLease,
    ErasedLease,
    SharedErasedLease,
)
from ..memory.buffer import PreparedValues
from std.collections import Array


struct CleanupRecord[E: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    """Intrusive cleanup cell reserved before the corresponding source callback.

    Only ReadyCleanup initializes a live reason. The unique chain owns each
    cell until pop or iterative retirement returns it to its original pool.
    """

    var _unsafe_failure: Optional[CleanupFailure[Self.E]]
    var _unsafe_next: Optional[SlotLease[Self]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        # SAFETY: Every recursive link owns the same CleanupRecord[E]; audit E once.
        require_owned_capture[Self.E]()

    def __init__(out self, var failure: CleanupFailure[Self.E]):
        self._unsafe_failure = failure^
        self._unsafe_next = None


struct ReadyCleanup[E: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    """Initialized cleanup custody, consuming previously admitted storage."""

    var _unsafe_owner: SlotLease[CleanupRecord[Self.E]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        # SAFETY: Typed initialization retains exactly CleanupRecord[E] until transfer.
        require_owned_capture[Self.E]()

    def __init__(
        out self,
        var reservation: Reservation[CleanupRecord[Self.E]],
        var failure: CleanupFailure[Self.E],
    ):
        self._unsafe_owner = reservation^.initialize(
            CleanupRecord[Self.E](failure^)
        )

    def __init__(
        out self, *, var initialized_owner: SlotLease[CleanupRecord[Self.E]]
    ):
        """Internal: transfer a detached cell containing one initialized failure.
        """
        self._unsafe_owner = initialized_owner^

    def _take_owner(deinit self) -> SlotLease[CleanupRecord[Self.E]]:
        return self._unsafe_owner^


@fieldwise_init
struct _CleanupAdmissionState[E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    """Actual remaining reservations and policy of one prepared report."""

    var targets: RuntimeErrorMapTarget[Self.E]
    var retained: Int
    var count: Int
    var omitted: UInt
    var saturated: Bool
    var has_summary: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()

    def take_parts(
        deinit self,
    ) -> Tuple[RuntimeErrorMapTarget[Self.E], Int, Int, UInt, Bool, Bool]:
        return (
            self.targets^,
            self.retained,
            self.count,
            self.omitted,
            self.saturated,
            self.has_summary,
        )


struct CleanupCustody[E: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    """Ordered, allocation-free custody of already-admitted cleanup records."""

    var _unsafe_head: Optional[SlotLease[CleanupRecord[Self.E]]]
    var _unsafe_tail: Optional[
        Pointer[CleanupRecord[Self.E], MutUnsafeUntrackedOrigin]
    ]
    var _unsafe_count: Int
    var _unsafe_admission: Optional[_CleanupAdmissionState[Self.E]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        # SAFETY: All cells own E; native tails remain retained by the unique owning chain.
        require_owned_capture[Self.E]()

    def __init__(out self):
        self._unsafe_head = None
        self._unsafe_tail = None
        self._unsafe_count = 0
        self._unsafe_admission = None

    def count(self) -> Int:
        """Number of owned cleanup cells; raw metadata is an unsafe boundary."""
        return self._unsafe_count

    def __deinit__(deinit self):
        while self._unsafe_head:
            var owner = self._unsafe_head.take()
            if owner.value()._unsafe_next:
                self._unsafe_head = owner.value()._unsafe_next.take()
            _ = owner^

    def append(mut self, var ready: ReadyCleanup[Self.E]):
        """Transfer one initialized record without requesting any storage."""
        self._unsafe_admission = None
        var owner = ready^._take_owner()
        # SAFETY: the linked unique SlotLease chain retains this pool address.
        # Append/pop are exclusive; the pointer is cleared before last retirement.
        var tail = Pointer[CleanupRecord[Self.E], MutUnsafeUntrackedOrigin](
            unsafe_from_address=owner.address()
        )
        if case .some(tail_owner) = self._unsafe_tail:
            tail_owner[]._unsafe_next = owner^
        else:
            self._unsafe_head = owner^
        self._unsafe_tail = tail
        # Each disjoint cell contains a multiword owning handle. Addressable
        # live cells cannot approach Int.max; only unsafe metadata can violate it.
        self._unsafe_count += 1

    def append_custody(mut self, var additional: Self):
        """Splice another ordered chain without allocation or payload moves."""
        if not additional._unsafe_head:
            return
        self._unsafe_admission = None
        if case .some(tail_owner) = self._unsafe_tail:
            tail_owner[]._unsafe_next = additional._unsafe_head.take()
        else:
            self._unsafe_head = additional._unsafe_head.take()
        self._unsafe_tail = additional._unsafe_tail
        self._unsafe_count += additional._unsafe_count
        additional._unsafe_tail = None
        additional._unsafe_count = 0

    def pop(mut self) -> Optional[CleanupFailure[Self.E]]:
        """Transfer the first observed failure and retire its detached cell."""
        if not self._unsafe_head:
            return None
        self._unsafe_admission = None
        var owner = self._unsafe_head.take()
        if owner.value()._unsafe_next:
            self._unsafe_head = owner.value()._unsafe_next.take()
        if not self._unsafe_head:
            self._unsafe_tail = None
        self._unsafe_count -= 1
        return owner.value()._unsafe_failure.take()

    def pop_ready(mut self) -> Optional[ReadyCleanup[Self.E]]:
        """Detach the first initialized cell while preserving its storage owner.
        """
        if not self._unsafe_head:
            return None
        self._unsafe_admission = None
        var owner = self._unsafe_head.take()
        if owner.value()._unsafe_next:
            self._unsafe_head = owner.value()._unsafe_next.take()
        if not self._unsafe_head:
            self._unsafe_tail = None
        self._unsafe_count -= 1
        return ReadyCleanup[Self.E](initialized_owner=owner^)

    def visit[F: def(CleanupFailure[Self.E]) -> None](self, consume: F):
        """Borrow all failures in observation order, retaining every cell."""
        guard case .some(first_owner) = self._unsafe_head else:
            return
        # SAFETY: immutable traversal is confined to this live owning custody.
        var current = Pointer[CleanupRecord[Self.E], origin_of(self)](
            unsafe_from_address=first_owner.address()
        )
        while True:
            if case .some(reason) = current[]._unsafe_failure:
                consume(reason)
            guard case .some(next_owner) = current[]._unsafe_next else:
                break
            current = Pointer[CleanupRecord[Self.E], origin_of(self)](
                unsafe_from_address=next_owner.address()
            )


struct Finalization[E: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    """A complete primary and nonempty ordered, physically admitted cleanups."""

    var primary: PrimaryOutcome[Self.E]
    var cleanups: CleanupCustody[Self.E]

    @staticmethod
    @inline(.always)
    def audit_capture():
        # SAFETY: The primary and every admitted cleanup own the same validated E.
        require_owned_capture[Self.E]()

    def __init__(
        out self,
        var primary: PrimaryOutcome[Self.E],
        var first: ReadyCleanup[Self.E],
    ):
        self.primary = primary^
        self.cleanups = CleanupCustody[Self.E]()
        self.cleanups.append(first^)

    def append_cleanup(mut self, var failure: ReadyCleanup[Self.E]):
        self.cleanups.append(failure^)

    def _take_parts(
        deinit self,
    ) -> Tuple[PrimaryOutcome[Self.E], CleanupCustody[Self.E]]:
        return (self.primary^, self.cleanups^)

    def __init__(
        out self,
        *,
        var primary: PrimaryOutcome[Self.E],
        var transferred_cleanups: CleanupCustody[Self.E],
    ):
        """Internal: transfer the custody of an existing finalization report."""
        self.primary = primary^
        self.cleanups = transferred_cleanups^


trait UnsafeErrorMapTarget(Deinitable, Movable):
    """Unsafe admission evidence for an infallible typed cleanup transfer.

    Implementors retain actual reservations for MappedError and report their
    exact remaining count. Taking after a positive available() consumes one
    reservation without allocating, refusing, or changing the payload layout.
    """

    comptime MappedError: Movable & Deinitable

    def available(self) -> Int:
        ...

    def _unsafe_take_slot(
        mut self,
    ) -> Reservation[CleanupRecord[Self.MappedError]]:
        ...


struct RuntimeErrorMapTarget[E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture, UnsafeErrorMapTarget
):
    """Every reported available record is an actual preheld typed reservation.
    """

    comptime MappedError = Self.E
    var _records: PreparedValues[Reservation[CleanupRecord[Self.E]]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()

    def __init__(
        out self, memory: PreparedMemory, count: Int
    ) raises MemoryError:
        self._records = PreparedValues[Reservation[CleanupRecord[Self.E]]](
            memory, count
        )
        for _ in range(count):
            self._records.append(memory.reserve[CleanupRecord[Self.E]]())

    def available(self) -> Int:
        return len(self._records)

    def _unsafe_take_slot(mut self) -> Reservation[CleanupRecord[Self.E]]:
        # The generic mapper checks its complete required count before the
        # first call. No partial mapped report can request extra admission.
        var owned = self._records.pop()
        return owned.take()


struct ErrorMapAdmission[E: Movable & Deinitable, capacity: Int](
    UnsafeAuditedCapture, UnsafeErrorMapTarget
):
    """Target cleanup storage physically reserved before source callbacks.

    The interpreter must validate source cleanup demand against capacity before
    invoking source effects. Mapping never requests more memory after failure.
    """

    var _unsafe_slots: Array[
        Optional[Reservation[CleanupRecord[Self.E]]], Self.capacity
    ]
    var _unsafe_reserved: Int
    var _unsafe_next: Int
    comptime MappedError = Self.E

    @staticmethod
    @inline(.always)
    def audit_capture():
        # SAFETY: Each reserved destination is exactly CleanupRecord[E].
        require_owned_capture[Self.E]()

    def __init__(
        out self, memory: PreparedMemory, demand: Int = Self.capacity
    ) raises MemoryError:
        comptime assert (
            Self.capacity >= 0
        ), "mapping capacity must be nonnegative"
        if demand < 0 or demand > Self.capacity:
            raise MemoryError(MemoryError.ValueTooLarge, demand, Self.capacity)
        self._unsafe_slots = Array[
            Optional[Reservation[CleanupRecord[Self.E]]], Self.capacity
        ](
            fill_with=lambda (index: Int) -> Optional[
                Reservation[CleanupRecord[Self.E]]
            ]: None
        )
        self._unsafe_reserved = demand
        self._unsafe_next = 0
        for index in range(demand):
            self._unsafe_slots[index] = memory.reserve[CleanupRecord[Self.E]]()

    def available(self) -> Int:
        return self._unsafe_reserved - self._unsafe_next

    def _unsafe_take_slot(mut self) -> Reservation[CleanupRecord[Self.E]]:
        # The complete source count is checked before the first map callback.
        var result = self._unsafe_slots[self._unsafe_next].take()
        self._unsafe_next += 1
        return result^


trait ErrorDomain(Movable):
    """An associated owned error type without a classification obligation."""

    comptime E: Movable & Deinitable


trait FailurePolicy(ErrorDomain):
    """Exhaustive nonraising classification after cleanup has fully settled.

    Implementations must return bounded, allocation-free errors. Mojo checks
    callback coverage and nonraising signatures; allocation behavior requires
    evidence from the concrete policy implementation.
    """

    def refusal(self, var reason: Refusal) -> Self.E:
        ...

    def interruption(self) -> Self.E:
        ...

    def provider_failure(self, reason: ProviderFailure) -> Self.E:
        ...

    def defect(self, var reason: Defect) -> Self.E:
        ...

    def finalization(self, var reason: Finalization[Self.E]) -> Self.E:
        ...


struct FailureReason[E: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    """Unclassified terminal reason. No finite cleanup buffer can truncate it.
    """

    var _arm: Variant[
        _Failure[Self.E],
        Refusal,
        Interrupted,
        ProviderFailure,
        Defect,
        Finalization[Self.E],
    ]

    @staticmethod
    @inline(.always)
    def audit_capture():
        # The closed sum owns E/custody and audited runtime diagnostic owners.
        Defect.audit_capture()
        require_owned_capture[Self.E]()

    def __init__[T: Movable](out self, var arm: T):
        self._arm = Variant[
            _Failure[Self.E],
            Refusal,
            Interrupted,
            ProviderFailure,
            Defect,
            Finalization[Self.E],
        ](arm^)

    @staticmethod
    def expected(var error: Self.E) -> Self:
        return Self(_Failure[Self.E](error^))

    @staticmethod
    def refused(var reason: Refusal) -> Self:
        return Self(reason^)

    @staticmethod
    def interrupted() -> Self:
        return Self(Interrupted())

    @staticmethod
    def provider_failed(reason: ProviderFailure) -> Self:
        return Self(reason)

    @staticmethod
    def defected(var reason: Defect) -> Self:
        return Self(reason^)

    @staticmethod
    def finalization_failed(var reason: Finalization[Self.E]) -> Self:
        return Self(reason^)

    def is_expected(self) -> Bool:
        return self._arm.isa[_Failure[Self.E]]()

    def is_interrupted(self) -> Bool:
        return self._arm.isa[Interrupted]()

    def _primary_is_interrupted(self) -> Bool:
        if self._arm.isa[Finalization[Self.E]]():
            return self._arm[Finalization[Self.E]].primary.is_interrupted()
        return self.is_interrupted()

    def visit[
        B: Movable,
        FE: def(Self.E) -> B,
        FR: def(Refusal) -> B,
        FI: def() -> B,
        FP: def(ProviderFailure) -> B,
        FD: def(Defect) -> B,
        FF: def(Finalization[Self.E]) -> B,
    ](
        self,
        expected: FE,
        refused: FR,
        interrupted: FI,
        provider_failed: FP,
        defected: FD,
        finalized: FF,
    ) -> B:
        """Borrow one complete reason without copying or classifying any E."""
        if self._arm.isa[_Failure[Self.E]]():
            return expected(self._arm[_Failure[Self.E]].error)
        if self._arm.isa[Refusal]():
            return refused(self._arm[Refusal])
        if self._arm.isa[Interrupted]():
            return interrupted()
        if self._arm.isa[ProviderFailure]():
            return provider_failed(self._arm[ProviderFailure])
        if self._arm.isa[Defect]():
            return defected(self._arm[Defect])
        return finalized(self._arm[Finalization[Self.E]])

    def take_expected(deinit self) raises Self -> Self.E:
        if self.is_expected():
            var arm = self._arm^.unwrap[_Failure[Self.E]]()
            return arm^.take()
        raise self^

    def take_defect(deinit self) raises Self -> Defect:
        """Extract a defect or transfer the complete unchanged other reason."""
        if self._arm.isa[Defect]():
            return self._arm^.unwrap[Defect]()
        raise self^

    def take_finalization(deinit self) raises Self -> Finalization[Self.E]:
        """Extract a compound or return the complete unchanged other reason."""
        if self._arm.isa[Finalization[Self.E]]():
            return self._arm^.unwrap[Finalization[Self.E]]()
        raise self^

    def into_primary(
        deinit self,
    ) raises Finalization[Self.E] -> PrimaryOutcome[Self.E]:
        """Return a base primary or transfer an existing compound for splicing.
        """
        if self._arm.isa[_Failure[Self.E]]():
            var arm = self._arm^.unwrap[_Failure[Self.E]]()
            return PrimaryOutcome[Self.E].failed(arm^.take())
        if self._arm.isa[Refusal]():
            return PrimaryOutcome[Self.E].refused(self._arm^.unwrap[Refusal]())
        if self._arm.isa[Interrupted]():
            return PrimaryOutcome[Self.E].interrupted()
        if self._arm.isa[ProviderFailure]():
            return PrimaryOutcome[Self.E].provider_failed(
                self._arm^.unwrap[ProviderFailure]()
            )
        if self._arm.isa[Defect]():
            return PrimaryOutcome[Self.E].defected(self._arm^.unwrap[Defect]())
        raise self._arm^.unwrap[Finalization[Self.E]]()

    def into_cleanup(
        deinit self,
    ) raises Finalization[Self.E] -> CleanupFailure[Self.E]:
        """Preserve a compound intact so its primary/children can be flattened.
        """
        if self._arm.isa[_Failure[Self.E]]():
            var arm = self._arm^.unwrap[_Failure[Self.E]]()
            return CleanupFailure[Self.E].failure(arm^.take())
        if self._arm.isa[Refusal]():
            return CleanupFailure[Self.E].refused(self._arm^.unwrap[Refusal]())
        if self._arm.isa[Interrupted]():
            return CleanupFailure[Self.E].interrupted()
        if self._arm.isa[ProviderFailure]():
            return CleanupFailure[Self.E].provider_failed(
                self._arm^.unwrap[ProviderFailure]()
            )
        if self._arm.isa[Defect]():
            return CleanupFailure[Self.E].defect(self._arm^.unwrap[Defect]())
        raise self._arm^.unwrap[Finalization[Self.E]]()

    def map_error[
        E2: Movable & Deinitable,
        transform: def(var Self.E) thin -> E2,
        capacity: Int,
    ](
        deinit self, mut target: ErrorMapAdmission[E2, capacity]
    ) raises ErrorMapRefusal[Self.E] -> FailureReason[E2]:
        """Map expected payloads into preadmitted target cells without allocation.

        Insufficient target custody preserves the whole source and invokes no
        mapper. Runners must reject insufficient demand before source effects.
        """
        if self._arm.isa[Finalization[Self.E]]():
            var needed = self._arm[Finalization[Self.E]].cleanups.count()
            if needed > target.available():
                raise ErrorMapRefusal[Self.E](
                    self^,
                    Refusal(0, 0, 0, MemoryError.NoSlot),
                    needed,
                    target.available(),
                )
        return self^._unsafe_map_error_admitted[E2, transform, capacity](target)

    def map_error_with[
        E2: Movable & Deinitable,
        capacity: Int,
        F: def(var Self.E) -> E2,
    ](
        deinit self, mapper: F, mut target: ErrorMapAdmission[E2, capacity]
    ) raises ErrorMapRefusal[Self.E] -> FailureReason[E2]:
        """Map expected payloads into preadmitted target cells without allocation.

        Insufficient target custody preserves the whole source and invokes no
        mapper. Runners must reject insufficient demand before source effects.
        """
        if self._arm.isa[Finalization[Self.E]]():
            var needed = self._arm[Finalization[Self.E]].cleanups.count()
            if needed > target.available():
                raise ErrorMapRefusal[Self.E](
                    self^,
                    Refusal(0, 0, 0, MemoryError.NoSlot),
                    needed,
                    target.available(),
                )
        return self^._unsafe_map_error_admitted_with[E2, capacity](
            target, mapper
        )

    def map_error_target_with[
        Target: UnsafeErrorMapTarget,
        F: def(var Self.E) -> Target.MappedError,
    ](deinit self, mapper: F, mut target: Target) raises ErrorMapRefusal[
        Self.E
    ] -> FailureReason[Target.MappedError]:
        """Map into an admitted runtime or static target, preserving shortage.
        """
        var needed = self.cleanup_count()
        if needed > target.available():
            raise ErrorMapRefusal[Self.E](
                self^,
                Refusal(0, 0, 0, MemoryError.NoSlot),
                needed,
                target.available(),
            )
        return self^._unsafe_map_error_target_with(target, mapper)

    def cleanup_count(self) -> Int:
        """Number of retained cleanup cells requiring target admission."""
        if self._arm.isa[Finalization[Self.E]]():
            return self._arm[Finalization[Self.E]].cleanups.count()
        return 0

    def try_clone_target_with[
        Target: UnsafeErrorMapTarget,
        F: def(Self.E) raises MemoryError -> Target.MappedError,
    ](
        self,
        cloner: F,
        mut target: Target,
    ) raises MemoryError -> FailureReason[
        Target.MappedError
    ]:
        """Clone a complete borrowed reason into preadmitted typed cleanup cells.

        Demand is checked before any cloner callback. A fallible cloner may only
        acquire independent payload ownership; the source remains unchanged on
        every return or refusal. Partial new custody retires on failure.
        """
        var needed = self.cleanup_count()
        if needed > target.available():
            raise MemoryError(MemoryError.NoSlot, needed, target.available())
        if self._arm.isa[_Failure[Self.E]]():
            return FailureReason[Target.MappedError].expected(
                cloner(self._arm[_Failure[Self.E]].error)
            )
        if self._arm.isa[Refusal]():
            return FailureReason[Target.MappedError].refused(
                self._arm[Refusal].try_clone()
            )
        if self._arm.isa[Interrupted]():
            return FailureReason[Target.MappedError].interrupted()
        if self._arm.isa[ProviderFailure]():
            return FailureReason[Target.MappedError].provider_failed(
                self._arm[ProviderFailure]
            )
        if self._arm.isa[Defect]():
            return FailureReason[Target.MappedError].defected(
                self._arm[Defect].try_clone()
            )
        ref details = self._arm[Finalization[Self.E]]
        var primary = details.primary.try_clone_with[Target.MappedError](cloner)
        var cleanups = CleanupCustody[Target.MappedError]()
        if case .some(head) = details.cleanups._unsafe_head:
            var current = Pointer[CleanupRecord[Self.E], origin_of(self)](
                unsafe_from_address=head.address()
            )
            while True:
                var copied = (
                    current[]
                    ._unsafe_failure.value()
                    .try_clone_with[Target.MappedError](cloner)
                )
                var slot = target._unsafe_take_slot()
                cleanups.append(
                    ReadyCleanup[Target.MappedError](slot^, copied^)
                )
                guard case .some(next_owner) = current[]._unsafe_next else:
                    break
                current = Pointer[CleanupRecord[Self.E], origin_of(self)](
                    unsafe_from_address=next_owner.address()
                )
        return FailureReason[Target.MappedError].finalization_failed(
            Finalization[Target.MappedError](
                primary=primary^, transferred_cleanups=cleanups^
            )
        )

    def _map_error_reusing[
        transform: def(var Self.E) thin -> Self.E
    ](deinit self) -> Self:
        """Rewrite expected errors without replacing same-typed cleanup cells.
        """
        if self.is_expected():
            var arm = self._arm^.unwrap[_Failure[Self.E]]()
            return Self.expected(transform(arm^.take()))
        if not self._arm.isa[Finalization[Self.E]]():
            return self^
        var details = self._arm^.unwrap[Finalization[Self.E]]()
        var primary, source = details^._take_parts()
        var mapped_primary = primary^.map_error[Self.E, transform]()
        var mapped = CleanupCustody[Self.E]()
        while case .some(var ready) = source.pop_ready():
            var owner = ready^._take_owner()
            var reason = owner.value()._unsafe_failure.take()
            owner.value()._unsafe_failure = (
                reason^.map_error[Self.E, transform]()
            )
            mapped.append(ReadyCleanup[Self.E](initialized_owner=owner^))
        return Self.finalization_failed(
            Finalization[Self.E](
                primary=mapped_primary^, transferred_cleanups=mapped^
            )
        )

    def _map_error_reusing_with[
        F: def(var Self.E) -> Self.E
    ](deinit self, mapper: F) -> Self:
        """Rewrite expected errors without replacing same-typed cleanup cells.
        """
        if self.is_expected():
            var arm = self._arm^.unwrap[_Failure[Self.E]]()
            return Self.expected(mapper(arm^.take()))
        if not self._arm.isa[Finalization[Self.E]]():
            return self^
        var details = self._arm^.unwrap[Finalization[Self.E]]()
        var primary, source = details^._take_parts()
        var mapped_primary = primary^.map_error_with[Self.E](mapper)
        var mapped = CleanupCustody[Self.E]()
        while case .some(var ready) = source.pop_ready():
            var owner = ready^._take_owner()
            var reason = owner.value()._unsafe_failure.take()
            owner.value()._unsafe_failure = reason^.map_error_with[Self.E](
                mapper
            )
            mapped.append(ReadyCleanup[Self.E](initialized_owner=owner^))
        return Self.finalization_failed(
            Finalization[Self.E](
                primary=mapped_primary^, transferred_cleanups=mapped^
            )
        )

    def _unsafe_map_error_admitted[
        E2: Movable & Deinitable,
        transform: def(var Self.E) thin -> E2,
        capacity: Int,
    ](
        deinit self, mut target: ErrorMapAdmission[E2, capacity]
    ) -> FailureReason[E2]:
        """Internal: consume a reason under a validated target-storage witness.

        Caller obligations: source cleanup_count <= target.available(), checked
        before the first mapper callback. Prepared runners can admit that demand
        before source effects; ordinary runners use the actual completed report.
        Every target reservation must belong to this invocation's selected R.
        The destination record layout is CleanupRecord[E2]; each initialized
        owner moves into the result and is retired by its CleanupCustody.
        """
        if self._arm.isa[_Failure[Self.E]]():
            var arm = self._arm^.unwrap[_Failure[Self.E]]()
            return FailureReason[E2].expected(transform(arm^.take()))
        if self._arm.isa[Refusal]():
            return FailureReason[E2].refused(self._arm^.unwrap[Refusal]())
        if self._arm.isa[Interrupted]():
            return FailureReason[E2].interrupted()
        if self._arm.isa[ProviderFailure]():
            return FailureReason[E2].provider_failed(
                self._arm^.unwrap[ProviderFailure]()
            )
        if self._arm.isa[Defect]():
            return FailureReason[E2].defected(self._arm^.unwrap[Defect]())
        var details = self._arm^.unwrap[Finalization[Self.E]]()
        var primary: PrimaryOutcome[Self.E]
        var source: CleanupCustody[Self.E]
        primary, source = details^._take_parts()
        var mapped_primary = primary^.map_error[E2, transform]()
        var mapped_cleanup = CleanupCustody[E2]()
        while case .some(var reason) = source.pop():
            var reservation = target._unsafe_take_slot()
            var mapped = reason^.map_error[E2, transform]()
            mapped_cleanup.append(ReadyCleanup[E2](reservation^, mapped^))
        return FailureReason[E2].finalization_failed(
            Finalization[E2](
                primary=mapped_primary^, transferred_cleanups=mapped_cleanup^
            )
        )

    def _unsafe_map_error_admitted_with[
        E2: Movable & Deinitable,
        capacity: Int,
        F: def(var Self.E) -> E2,
    ](
        deinit self, mut target: ErrorMapAdmission[E2, capacity], mapper: F
    ) -> FailureReason[E2]:
        """Internal: consume a reason under a validated target-storage witness.

        Caller obligations: source cleanup_count <= target.available(), checked
        before the first mapper callback. Prepared runners can reserve that
        demand before source effects; ordinary runners use the completed report.
        Every target reservation must belong to this invocation's selected R.
        The destination record layout is CleanupRecord[E2]; each initialized
        owner moves into the result and is retired by its CleanupCustody.
        """
        if self._arm.isa[_Failure[Self.E]]():
            var arm = self._arm^.unwrap[_Failure[Self.E]]()
            return FailureReason[E2].expected(mapper(arm^.take()))
        if self._arm.isa[Refusal]():
            return FailureReason[E2].refused(self._arm^.unwrap[Refusal]())
        if self._arm.isa[Interrupted]():
            return FailureReason[E2].interrupted()
        if self._arm.isa[ProviderFailure]():
            return FailureReason[E2].provider_failed(
                self._arm^.unwrap[ProviderFailure]()
            )
        if self._arm.isa[Defect]():
            return FailureReason[E2].defected(self._arm^.unwrap[Defect]())
        var details = self._arm^.unwrap[Finalization[Self.E]]()
        var primary: PrimaryOutcome[Self.E]
        var source: CleanupCustody[Self.E]
        primary, source = details^._take_parts()
        var mapped_primary = primary^.map_error_with[E2](mapper)
        var mapped_cleanup = CleanupCustody[E2]()
        while case .some(var reason) = source.pop():
            var reservation = target._unsafe_take_slot()
            var mapped = reason^.map_error_with[E2](mapper)
            mapped_cleanup.append(ReadyCleanup[E2](reservation^, mapped^))
        return FailureReason[E2].finalization_failed(
            Finalization[E2](
                primary=mapped_primary^, transferred_cleanups=mapped_cleanup^
            )
        )

    def _unsafe_map_error_target_with[
        Target: UnsafeErrorMapTarget,
        F: def(var Self.E) -> Target.MappedError,
    ](deinit self, mut target: Target, mapper: F) -> FailureReason[
        Target.MappedError
    ]:
        """Internal: consume a reason under a validated target-storage witness.

        Caller obligations: source cleanup_count <= target.available(), derived
        from the source graph's checked cleanup demand BEFORE any source effect.
        Every target reservation must belong to this invocation's selected R.
        The destination record layout is CleanupRecord[Target.MappedError]; each initialized
        owner moves into the result and is retired by its CleanupCustody.
        """
        if self._arm.isa[_Failure[Self.E]]():
            var arm = self._arm^.unwrap[_Failure[Self.E]]()
            return FailureReason[Target.MappedError].expected(
                mapper(arm^.take())
            )
        if self._arm.isa[Refusal]():
            return FailureReason[Target.MappedError].refused(
                self._arm^.unwrap[Refusal]()
            )
        if self._arm.isa[Interrupted]():
            return FailureReason[Target.MappedError].interrupted()
        if self._arm.isa[ProviderFailure]():
            return FailureReason[Target.MappedError].provider_failed(
                self._arm^.unwrap[ProviderFailure]()
            )
        if self._arm.isa[Defect]():
            return FailureReason[Target.MappedError].defected(
                self._arm^.unwrap[Defect]()
            )
        var details = self._arm^.unwrap[Finalization[Self.E]]()
        var primary: PrimaryOutcome[Self.E]
        var source: CleanupCustody[Self.E]
        primary, source = details^._take_parts()
        var mapped_primary = primary^.map_error_with[Target.MappedError](mapper)
        var mapped_cleanup = CleanupCustody[Target.MappedError]()
        while case .some(var reason) = source.pop():
            var reservation = target._unsafe_take_slot()
            var mapped = reason^.map_error_with[Target.MappedError](mapper)
            mapped_cleanup.append(
                ReadyCleanup[Target.MappedError](reservation^, mapped^)
            )
        return FailureReason[Target.MappedError].finalization_failed(
            Finalization[Target.MappedError](
                primary=mapped_primary^, transferred_cleanups=mapped_cleanup^
            )
        )

    def _take_arm(
        deinit self,
    ) -> Variant[
        _Failure[Self.E],
        Refusal,
        Interrupted,
        ProviderFailure,
        Defect,
        Finalization[Self.E],
    ]:
        return self._arm^


struct ErrorMapRefusal[E: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    """An unchanged source report and the facts of insufficient map admission.
    """

    var source: FailureReason[Self.E]
    var refusal: Refusal
    var needed_records: Int
    var available_records: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        # SAFETY: The unchanged source and refusal cause retain audited owners.
        require_owned_capture[Self.E]()

    def __init__(
        out self,
        var source: FailureReason[Self.E],
        var refusal: Refusal,
        needed_records: Int,
        available_records: Int,
    ):
        self.source = source^
        self.refusal = refusal^
        self.needed_records = needed_records
        self.available_records = available_records

    def take_source(deinit self) -> FailureReason[Self.E]:
        return self.source^


def classify[
    P: FailurePolicy
](var reason: FailureReason[P.E], policy: P) -> P.E:
    var arm = reason^._take_arm()
    if arm.isa[_Failure[P.E]]():
        var error = arm^.unwrap[_Failure[P.E]]()
        return error^.take()
    if arm.isa[Refusal]():
        return policy.refusal(arm^.unwrap[Refusal]())
    if arm.isa[Interrupted]():
        return policy.interruption()
    if arm.isa[ProviderFailure]():
        return policy.provider_failure(arm^.unwrap[ProviderFailure]())
    if arm.isa[Defect]():
        return policy.defect(arm^.unwrap[Defect]())
    return policy.finalization(arm^.unwrap[Finalization[P.E]]())


@fieldwise_init
struct OutcomeStatus(
    Copyable, Equatable, ImplicitlyCopyable, Movable, Writable
):
    """Terminal classification. Observing it does not consume or recover errors.
    """

    comptime Succeeded = Self(1)
    comptime Failed = Self(2)
    comptime Defected = Self(3)
    comptime Interrupted = Self(4)
    comptime FinalizationFailed = Self(5)
    var code: Int

    def is_succeeded(self) -> Bool:
        return self.code == 1

    def is_failed(self) -> Bool:
        return self.code == 2

    def is_defected(self) -> Bool:
        return self.code == 3

    def is_interrupted(self) -> Bool:
        return self.code == 4

    def is_finalization_failed(self) -> Bool:
        return self.code == 5

    def __eq__(self, other: Self) -> Bool:
        return self.code == other.code

    @staticmethod
    def of[
        A: Movable & Deinitable, E: Movable & Deinitable
    ](outcome: Outcome[A, FailureReason[E]]) -> Self:
        return outcome.visit[Self](
            lambda (value: A) -> Self: Self.Succeeded,
            lambda (reason: FailureReason[E]) -> Self: Self.of_reason(reason),
        )

    @staticmethod
    def of_reason[E: Movable & Deinitable](reason: FailureReason[E]) -> Self:
        if reason.is_expected():
            return Self.Failed
        if reason.is_interrupted():
            return Self.Interrupted
        if reason._arm.isa[Finalization[E]]():
            return Self.FinalizationFailed
        return Self.Defected

    def write_to[W: Writer](self, mut writer: W):
        if self.code == 1:
            writer.write("OutcomeStatus.Succeeded")
        elif self.code == 2:
            writer.write("OutcomeStatus.Failed")
        elif self.code == 3:
            writer.write("OutcomeStatus.Defected")
        elif self.code == 4:
            writer.write("OutcomeStatus.Interrupted")
        else:
            writer.write("OutcomeStatus.FinalizationFailed")


comptime FiberStatus = OutcomeStatus


struct PrimaryOutcomeRef[origin: ImmOrigin, E: Movable & Deinitable](
    Copyable, Movable
):
    """Borrowed immutable view of a PrimaryOutcome during release/finalization.
    """

    var _primary: Pointer[PrimaryOutcome[Self.E], Self.origin]

    def __init__(out self, ref[Self.origin] primary: PrimaryOutcome[Self.E]):
        self._primary = Pointer(to=primary)

    def get(self) -> ref[Self.origin] PrimaryOutcome[Self.E]:
        return self._primary[]

    def is_succeeded(self) -> Bool:
        return self._primary[].is_success()

    def is_expected(self) -> Bool:
        return self._primary[].is_failure()

    def is_interrupted(self) -> Bool:
        return self._primary[].is_interrupted()

    def is_defected(self) -> Bool:
        return self._primary[].is_defect()


struct CleanupFailuresIntoIter[E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    """Owning iterator draining CleanupFailure entries in observation order."""

    var _custody: CleanupCustody[Self.E]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()

    def __init__(out self, var custody: CleanupCustody[Self.E]):
        self._custody = custody^

    def next(mut self) -> Optional[CleanupFailure[Self.E]]:
        return self._custody.pop()

    def remaining(self) -> Int:
        return self._custody.count()


struct CleanupFailures[E: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    """Ordered collection of admitted cleanup failures."""

    var _custody: CleanupCustody[Self.E]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()

    def __init__(out self):
        self._custody = CleanupCustody[Self.E]()

    def __init__(out self, var custody: CleanupCustody[Self.E]):
        self._custody = custody^

    def count(self) -> Int:
        return self._custody.count()

    def is_empty(self) -> Bool:
        return self._custody.count() == 0

    def push(mut self, var failure: ReadyCleanup[Self.E]):
        self._custody.append(failure^)

    def pop(mut self) -> Optional[CleanupFailure[Self.E]]:
        return self._custody.pop()

    def into_iter(deinit self) -> CleanupFailuresIntoIter[Self.E]:
        return CleanupFailuresIntoIter[Self.E](self._custody^)

    def into_custody(deinit self) -> CleanupCustody[Self.E]:
        return self._custody^


struct CleanupUnwinds(Movable):
    """Attempt independent cleanup actions while preserving the first failure.
    """

    var _first: Optional[Error]
    var _suppressed: Int

    def __init__(out self):
        self._first = None
        self._suppressed = 0

    def capture[F: def() raises -> None](mut self, action: F):
        try:
            action()
        except err:
            if not self._first:
                self._first = err^
            else:
                self._suppressed += 1

    def has_failure(self) -> Bool:
        return Bool(self._first)

    def suppressed_count(self) -> Int:
        return self._suppressed

    def finish(deinit self) raises:
        if self._first:
            raise self._first.take()
