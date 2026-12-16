"""Physical per-request result and full-error mapping admission."""
from ..core.capture import require_owned_capture, UnsafeAuditedCapture
from ..core.computation import Exit
from ..core.outcome import (
    RuntimeErrorMapTarget,
    CleanupRecord,
    FailureReason,
    ErrorMapRefusal,
    UnsafeErrorMapTarget,
    Refusal,
)
from ..memory.storage import (
    PreparedMemory,
    MemoryError,
    Reservation,
    SharedSlot,
)
from ..memory.buffer import PreparedValues
from ._request_roles import RequestResolverError, _PublicationFailure
from ._request_storage import _PreparedPools
from ._request_projection import _retain_cleanup_suffix


struct PreparedCompletion[A: Movable & Deinitable, E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    """Prehold success, primary/secondary errors, and mapped cleanup storage."""

    var _original: Optional[Reservation[ErrorMapRefusal[Self.E]]]
    var _publication: Optional[SharedSlot[_PublicationFailure[Self.E]]]
    var _value: Optional[Reservation[Self.A]]
    var _dynamic: Optional[PreparedMemory]
    var _errors: PreparedValues[Reservation[Self.E]]
    var _target: RuntimeErrorMapTarget[RequestResolverError[Self.E]]
    var _retained: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()

    def __init__(
        out self, memory: PreparedMemory, cleanup_count: Int
    ) raises MemoryError:
        if cleanup_count < -1 or cleanup_count == Int.max:
            raise MemoryError(MemoryError.ArithmeticOverflow)
        self._original = memory.reserve[ErrorMapRefusal[Self.E]]()
        self._publication = None
        self._retained = -1
        self._value = memory.reserve[Self.A]()
        self._dynamic = None
        if cleanup_count == -1:
            self._dynamic = memory.try_clone()
            self._errors = PreparedValues[Reservation[Self.E]].empty()
            self._target = RuntimeErrorMapTarget[RequestResolverError[Self.E]](
                memory, 0
            )
        else:
            self._errors = PreparedValues[Reservation[Self.E]](
                memory, cleanup_count + 1
            )
            for _ in range(cleanup_count + 1):
                self._errors.append(memory.reserve[Self.E]())
            self._target = RuntimeErrorMapTarget[RequestResolverError[Self.E]](
                memory, cleanup_count
            )

    def __init__(
        out self, control: PreparedMemory, pools: _PreparedPools[Self.A, Self.E]
    ) raises MemoryError:
        Self.audit_capture()
        self._original = control.reserve[ErrorMapRefusal[Self.E]]()
        self._publication = None
        self._value = pools.values.reserve[Self.A]()
        self._dynamic = None
        self._retained = pools.retained
        self._errors = PreparedValues[Reservation[Self.E]](
            control, pools.retained + 2
        )
        for _ in range(pools.retained + 2):
            self._errors.append(pools.errors.reserve[Self.E]())
        self._target = pools.target(control)

    @staticmethod
    def diagnostics[
        Value: Movable & Deinitable
    ](
        control: PreparedMemory, pools: _PreparedPools[Value, Self.E]
    ) raises MemoryError -> Self:
        # Only canonical mapped payload aliases are cloned; no fresh A or E
        # quota is charged for this separate prepared cleanup destination.
        return Self(unsafe_target=pools.target(control))

    @staticmethod
    def dynamic_diagnostics(control: PreparedMemory) raises MemoryError -> Self:
        var result = Self(
            unsafe_target=RuntimeErrorMapTarget[RequestResolverError[Self.E]](
                control, 0
            )
        )
        result._dynamic = control.try_clone()
        return result^

    def __init__(
        out self,
        *,
        var unsafe_target: RuntimeErrorMapTarget[RequestResolverError[Self.E]],
    ):
        self._original = None
        self._publication = None
        self._value = None
        self._dynamic = None
        self._retained = -1
        self._errors = PreparedValues[Reservation[Self.E]].empty()
        self._target = unsafe_target^

    @staticmethod
    def dynamic(memory: PreparedMemory) raises MemoryError -> Self:
        """Prehold the terminal value and complete original-refusal carrier.

        Actual error payload/cleanup demand is admitted once the source report
        is known. Any refusal retains that whole unchanged report.
        """
        return Self(memory, -1)

    def complete(
        deinit self,
        var source: Exit[Self.A, Self.E],
        batch_failure: Bool = False,
    ) -> Exit[SharedSlot[Self.A], RequestResolverError[Self.E]]:
        try:
            var value = source^.take()
            var reserved = self._value.take()
            return Exit[
                SharedSlot[Self.A], RequestResolverError[Self.E]
            ].success(reserved^.initialize(value^).share())
        except reason:
            return Exit[
                SharedSlot[Self.A], RequestResolverError[Self.E]
            ].failure(self^.map_failure(reason^, batch_failure))

    def map_failure(
        deinit self,
        var reason: FailureReason[Self.E],
        batch_failure: Bool = False,
    ) -> FailureReason[RequestResolverError[Self.E]]:
        if self._retained >= 0:
            reason = _retain_cleanup_suffix(reason^, self._retained)
        if self._dynamic:
            var memory = self._dynamic.take()
            var needed = reason.cleanup_count()
            var errors: PreparedValues[Reservation[Self.E]]
            var target: RuntimeErrorMapTarget[RequestResolverError[Self.E]]
            try:
                if needed == Int.max:
                    raise MemoryError(MemoryError.ArithmeticOverflow)
                errors = PreparedValues[Reservation[Self.E]](memory, needed + 1)
                for _ in range(needed + 1):
                    errors.append(memory.reserve[Self.E]())
                target = RuntimeErrorMapTarget[RequestResolverError[Self.E]](
                    memory, needed
                )
            except error:
                var facts = Refusal(
                    error.requested, error.available, 0, error.code
                )
                var unchanged = ErrorMapRefusal[Self.E](
                    reason^, facts^, needed, 0
                )
                var reserved = self._original.take()
                var retained = reserved^.initialize(unchanged^).share()
                return FailureReason[RequestResolverError[Self.E]].expected(
                    RequestResolverError[Self.E].memory_with_mapping(
                        error^, retained^
                    )
                )
            return Self._map_admitted(
                reason^, self._original.take(), errors^, target^, batch_failure
            )
        return Self._map_admitted(
            reason^,
            self._original.take(),
            self._errors^,
            self._target^,
            batch_failure,
        )

    @staticmethod
    def _map_admitted(
        var reason: FailureReason[Self.E],
        var original: Reservation[ErrorMapRefusal[Self.E]],
        var errors: PreparedValues[Reservation[Self.E]],
        var target: RuntimeErrorMapTarget[RequestResolverError[Self.E]],
        batch_failure: Bool,
    ) -> FailureReason[RequestResolverError[Self.E]]:
        def share(
            var error: Self.E,
        ) {mut errors, batch_failure} -> RequestResolverError[Self.E]:
            var available = errors.pop()
            var slot = available.take()
            var owner = slot^.initialize(error^).share()
            if batch_failure:
                return RequestResolverError[Self.E].batch_failed(owner^)
            return RequestResolverError[Self.E].request_failed(owner^)

        try:
            var mapped = reason^.map_error_target_with[
                RuntimeErrorMapTarget[RequestResolverError[Self.E]]
            ](share, target)
            return mapped^
        except refusal:
            var facts = MemoryError(
                refusal.refusal.code,
                refusal.refusal.requested_bytes,
                refusal.refusal.available_bytes,
            )
            var reserved = original^
            var retained = reserved^.initialize(refusal^).share()
            return FailureReason[RequestResolverError[Self.E]].expected(
                RequestResolverError[Self.E].memory_with_mapping(
                    facts^, retained^
                )
            )

    def _attach_publication(
        mut self, var owner: SharedSlot[_PublicationFailure[Self.E]]
    ):
        self._publication = owner^

    def _clone_publication(
        deinit self, reason: FailureReason[RequestResolverError[Self.E]]
    ) -> FailureReason[RequestResolverError[Self.E]]:
        var target = self._target^

        def clone(
            error: RequestResolverError[Self.E],
        ) raises MemoryError -> RequestResolverError[Self.E]:
            return error.try_clone()

        try:
            if self._dynamic:
                target = RuntimeErrorMapTarget[RequestResolverError[Self.E]](
                    self._dynamic.value(), reason.cleanup_count()
                )
            return reason.try_clone_target_with[
                RuntimeErrorMapTarget[RequestResolverError[Self.E]]
            ](clone, target)
        except refusal:
            # Batch preparation installs this alias before work. No ownership
            # acquisition follows the clone refusal, including OwnerLimit.
            if self._publication:
                return FailureReason[RequestResolverError[Self.E]].expected(
                    RequestResolverError[Self.E].memory_with_publication(
                        refusal^, self._publication.take()
                    )
                )
            return FailureReason[RequestResolverError[Self.E]].expected(
                RequestResolverError[Self.E].memory(refusal^)
            )
