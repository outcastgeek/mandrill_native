"""One guarded source transition with protected notification and permit release."""
from std.utils import Variant
from std.utils.lock import BlockingSpinLock, BlockingScopedLock
from .runtime import (
    AtomRef,
    memory_error,
    publication_error,
    admission_error,
    registry_error,
    pubsub_memory,
)
from .errors import AtomRefError
from ..registry.runtime import AtomChanges
from ..registry.error import AtomRegistryError
from ...concurrent.pub_sub import PublishReport, PubSubShutdown, PubSubError
from ...concurrent.semaphore import (
    PreparedSemaphorePermit,
    PositiveWeight,
    SemaphoreError,
)
from ...core.computation import (
    Effect,
    EffectConstruction,
    Exit,
    HasMemory,
    _GraphState,
)
from ...core.outcome import Outcome, FailureReason, PrimaryOutcome
from ...core.defect import Defect, LibraryDefect
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...memory.storage import SharedSlot, PreparedMemory, MemoryError
from ...memory.cleanup import PreparedCleanupConfig
from ...runtime.poll import PendingOperation, ComposedOperation, RunContext
from ...scope.finalization import ensuring
from ...scope.resource import ResourceBinding
from ...scope.owner import ResourceValue


@fieldwise_init
struct _Notify(Movable):
    var changes: AtomChanges

    def take(deinit self) -> AtomChanges:
        return self.changes^


@fieldwise_init
struct _Publication(Movable):
    var outcome: Exit[NoneType, AtomRefError]

    def take(deinit self) -> Exit[NoneType, AtomRefError]:
        return self.outcome^


@fieldwise_init
struct _None(Movable):
    pass


struct _Decision(Movable):
    var gate: BlockingSpinLock
    var committed: Optional[Outcome[AtomChanges, AtomRegistryError]]
    var cleanup: Optional[Variant[_Notify, _Publication]]

    def __init__(out self):
        self.gate = BlockingSpinLock()
        self.committed = None
        self.cleanup = None


struct _Input[A: Movable & Deinitable](Movable):
    var gate: BlockingSpinLock
    var value: Optional[Self.A]

    def __init__(out self, var value: Self.A):
        self.gate = BlockingSpinLock()
        self.value = Optional[Self.A](value=value^)


@fieldwise_init
struct _Guard[A: Movable & Deinitable](Movable):
    var source: AtomRef[Self.A]
    var decision: SharedSlot[_Decision]
    var revision: UInt64


def _commit[A: Movable & Deinitable](capture: _Guard[A], value: A) -> Bool:
    var committed: Outcome[AtomChanges, AtomRegistryError]
    var accepted = False
    try:
        committed = .success(
            capture.source._registry.commit_source(
                capture.source._id, capture.source._owner
            )
        )
        accepted = True
    except error:
        committed = .failure(error^)
    if accepted:
        var revision = capture.source._revision._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=revision[].gate)):
            revision[].value = capture.revision
    var decision = capture.decision._unsafe_mut_pointer()
    with BlockingScopedLock(Pointer(to=decision[].gate)):
        decision[].committed = committed^
    return accepted


def _decide(
    capture: SharedSlot[_Decision],
    var published: Exit[PublishReport, AtomRefError],
) -> Exit[PublishReport, AtomRefError]:
    var pointer = capture._unsafe_mut_pointer()
    var committed: Optional[Outcome[AtomChanges, AtomRegistryError]] = None
    with BlockingScopedLock(Pointer(to=pointer[].gate)):
        if pointer[].committed:
            committed = pointer[].committed.take()
    var report: Optional[PublishReport] = None
    var failure: Optional[FailureReason[AtomRefError]] = None
    try:
        report = published^.take()
    except reason:
        failure = reason^
    if committed:
        var registry_failure: Optional[AtomRegistryError] = None
        var changes: Optional[AtomChanges] = None
        try:
            changes = committed.take().take()
        except error:
            registry_failure = error^
        if changes:
            with BlockingScopedLock(Pointer(to=pointer[].gate)):
                pointer[].cleanup = Variant[_Notify, _Publication](
                    _Notify(changes.take())
                )
        else:
            var cleanup = Exit[NoneType, AtomRefError].success(None)
            if failure:
                cleanup = .failure(failure.take())
            with BlockingScopedLock(Pointer(to=pointer[].gate)):
                pointer[].cleanup = Variant[_Notify, _Publication](
                    _Publication(cleanup^)
                )
            return .failure(
                FailureReason[AtomRefError].expected(
                    AtomRefError.registry(registry_failure.take())
                )
            )
    elif report:
        return .failure(
            FailureReason[AtomRefError].expected(AtomRefError.input_consumed())
        )
    if failure:
        return .failure(failure.take())
    return .success(report.take())


@fieldwise_init
struct _Notification[A: Movable & Deinitable](Movable):
    var source: AtomRef[Self.A]
    var decision: SharedSlot[_Decision]
    var controls: PreparedMemory
    var cleanup: Optional[PreparedCleanupConfig[AtomRefError]]


def _take_notification(
    decision: SharedSlot[_Decision],
) -> Optional[Variant[_Notify, _Publication]]:
    var pointer = decision._unsafe_mut_pointer()
    var cleanup: Optional[Variant[_Notify, _Publication]] = None
    with BlockingScopedLock(Pointer(to=pointer[].gate)):
        if pointer[].cleanup:
            cleanup = pointer[].cleanup.take()
        if not cleanup and pointer[].committed:
            try:
                cleanup = Variant[_Notify, _Publication](
                    _Notify(pointer[].committed.take().take())
                )
            except error:
                _ = error^
    return cleanup^


struct _NotifyOperation[AType: Movable & Deinitable, R: HasMemory](
    ComposedOperation, UnsafeAuditedCapture
):
    comptime E = FailureReason[AtomRefError]
    comptime A = NoneType
    var _capture: Pointer[_Notification[Self.AType], ImmUnsafeUntrackedOrigin]
    var _env: Pointer[Self.R, MutUnsafeUntrackedOrigin]
    var _program: Optional[Effect[NoneType, AtomRefError, Self.R]]
    var _graph: _GraphState[NoneType, AtomRefError, Self.R]
    var _context: Optional[RunContext]
    var _started: Bool
    var _done: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        # The canonical pending frame retains the constructor-paired capture
        # and R until this operation and its child cursor have retired.
        require_owned_capture[_Notification[Self.AType]]()
        require_owned_capture[Self.R]()

    def __init__(
        out self,
        capture: Pointer[_Notification[Self.AType], ImmUnsafeUntrackedOrigin],
        env: Pointer[Self.R, MutUnsafeUntrackedOrigin],
    ):
        self._capture = capture
        self._env = env
        self._program = None
        self._graph = _GraphState[NoneType, AtomRefError, Self.R]()
        self._context = None
        self._started = False
        self._done = False

    def __deinit__(deinit self):
        _ = self._graph^
        _ = self._program^
        _ = self._context^

    def cancelled(self) -> Self.E:
        return .interrupted()

    def driver_lost(self) -> Self.E:
        return .defected(Defect.library(LibraryDefect.ScopeCloseDriverDropped))

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Exit[NoneType, AtomRefError]]:
        if self._done:
            return None
        if not self._started:
            self._started = True
            var cleanup = _take_notification(self._capture[].decision)
            if not cleanup:
                self._done = True
                context._preserve_terminal_success = True
                return Exit[NoneType, AtomRefError].success(None)
            if cleanup.value().isa[_Publication]():
                self._done = True
                var outcome = cleanup.take().unwrap[_Publication]().take()
                if outcome.is_success():
                    context._preserve_terminal_success = True
                return outcome^
            var changes = cleanup.take().unwrap[_Notify]().take()
            try:
                var memory = self._capture[].controls.try_clone()
                self._context = context._cleanup_context()
                if self._capture[].cleanup:
                    var selected = EffectConstruction[AtomRefError, Self.R](
                        memory.try_clone(), committed_memory
                    )
                    self._program = (
                        self._capture[].source._registry.notify_with_storage[
                            AtomRefError, Self.R, committed_error_owned
                        ](changes^, selected, self._capture[].cleanup.value())
                    )
                else:
                    var notify = self._capture[].source._registry.notify[
                        Self.R
                    ](changes^)
                    self._program = notify^.map_error_with[
                        NoneType,
                        AtomRefError,
                        committed_error,
                        committed_memory,
                    ](None, memory)
            except error:
                self._done = True
                return Exit[NoneType, AtomRefError].failure(
                    .expected(committed_memory(error))
                )
        var ready = self._graph._unsafe_poll(
            self._program.value(), self._env[], context
        )
        if ready:
            self._done = True
            if ready.value().is_success():
                context._preserve_terminal_success = True
        return ready^

    def settle_driver_loss(mut self) -> Self.E:
        if self._program and self._context:
            var reason = self._graph._unsafe_settle_driver_loss(
                self._program.value(), self._env[], self._context.value()
            )
            if reason:
                return reason.take()
        return self.driver_lost()


def _start_notification[
    A: Movable & Deinitable, R: HasMemory
](capture: _Notification[A], mut env: R) -> _NotifyOperation[A, R]:
    return _NotifyOperation[A, R](
        Pointer[_Notification[A], ImmUnsafeUntrackedOrigin](
            unsafe_from_address=Int(Pointer(to=capture))
        ),
        Pointer[R, MutUnsafeUntrackedOrigin](
            unsafe_from_address=Int(Pointer(to=env))
        ),
    )


def committed_error_owned(var error: AtomRegistryError) -> AtomRefError:
    return AtomRefError.committed_without_invalidation(error^)


def committed_error(
    unused: NoneType, var error: AtomRegistryError
) -> AtomRefError:
    return AtomRefError.committed_without_invalidation(error^)


def committed_memory(error: MemoryError) -> AtomRefError:
    return AtomRefError.committed_without_invalidation(
        AtomRegistryError.from_memory(error.copy())
    )


def set_revision_held[
    A: Movable & Deinitable, R: HasMemory
](
    source: AtomRef[A],
    var next: A,
    revision: UInt64,
    mut construction: PreparedMemory,
) -> Effect[PublishReport, AtomRefError, R]:
    if revision == 0:
        return Effect[PublishReport, AtomRefError, R].fail_once[memory_error](
            AtomRefError.revision_exhausted(), construction
        )
    try:
        var decision = (
            source._allocator.reserve[_Decision]()
            .initialize(_Decision())
            .share()
        )
        var guarded = _Guard[A](
            source.try_clone(), decision.try_clone(), revision
        )
        var cleanup_config: Optional[PreparedCleanupConfig[AtomRefError]] = None
        if source._execution:
            cleanup_config = (
                source._execution.value().cleanup_config().try_clone()
            )
        var notification = _Notification[A](
            source.try_clone(),
            decision.try_clone(),
            construction.try_clone(),
            cleanup_config^,
        )
        var selected = EffectConstruction[PubSubError, R](
            construction.try_clone(), pubsub_memory
        )
        var publish = source._value.set_with_guard[_Guard[A], _commit[A], R](
            next^, guarded^, selected
        )
        var mapped = publish^.map_error_with[
            NoneType, AtomRefError, publication_error, memory_error
        ](None, construction)
        var decided = mapped^.fold_exit_with[
            SharedSlot[_Decision],
            PublishReport,
            AtomRefError,
            _decide,
            memory_error,
        ](decision^, construction)
        var cleanup = Effect[NoneType, AtomRefError, R].unsafe_pending_reason[
            _Notification[A],
            _NotifyOperation[A, R],
            _start_notification[A, R],
            memory_error,
        ](notification^, construction)
        return ensuring[PublishReport, AtomRefError, R, memory_error](
            decided^, cleanup^, construction
        )
    except error:
        return .refused(error^, memory_error)


@fieldwise_init
struct _Set[A: Movable & Deinitable](Movable):
    var source: AtomRef[Self.A]
    var input: SharedSlot[_Input[Self.A]]
    var controls: PreparedMemory


def _set[
    A: Movable & Deinitable, R: HasMemory
](
    capture: _Set[A],
    var permit: ResourceValue[PreparedSemaphorePermit],
    mut env: R,
) -> Effect[PublishReport, AtomRefError, R]:
    var pointer = capture.input._unsafe_mut_pointer()
    var next: Optional[A] = None
    with BlockingScopedLock(Pointer(to=pointer[].gate)):
        if pointer[].value:
            next = pointer[].value.take()
    var memory: PreparedMemory
    try:
        memory = capture.controls.try_clone()
    except error:
        return .refused(error^, memory_error)
    if not next:
        return .fail_once[memory_error](AtomRefError.input_consumed(), memory)
    var revision = capture.source._revision_now()
    if revision == UInt64.max:
        return .fail_once[memory_error](
            AtomRefError.revision_exhausted(), memory
        )
    return set_revision_held[A, R](
        capture.source, next.take(), revision + 1, memory
    )


struct _Release(PendingOperation):
    comptime A = NoneType
    comptime E = FailureReason[AtomRefError]
    var permit: Optional[PreparedSemaphorePermit]

    def __init__(out self, var permit: PreparedSemaphorePermit):
        self.permit = permit^

    def cancelled(self) -> Self.E:
        return .interrupted()

    def driver_lost(self) -> Self.E:
        return .defected(Defect.library(LibraryDefect.RunDriverDropped))

    def settle_driver_loss(mut self) -> Self.E:
        if self.permit:
            var permit = self.permit.take()
            try:
                _ = permit.release_now()
            except error:
                return .expected(AtomRefError.admission(error^))
        return self.driver_lost()

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Exit[NoneType, AtomRefError]]:
        if not self.permit:
            return None
        var permit = self.permit.take()
        try:
            _ = permit.release_now()
            return Exit[NoneType, AtomRefError].success(None)
        except error:
            return Exit[NoneType, AtomRefError].failure(
                .expected(AtomRefError.admission(error^))
            )


def _release(
    unused: NoneType,
    var permit: PreparedSemaphorePermit,
    primary: PrimaryOutcome[AtomRefError],
) raises FailureReason[AtomRefError] -> _Release:
    return _Release(permit^)


def mutation_use[
    A: Movable & Deinitable,
    B: Movable & Deinitable,
    R: HasMemory & Deinitable,
    C: Movable & Deinitable,
    body: def(
        C, var ResourceValue[PreparedSemaphorePermit], mut R
    ) thin -> Effect[B, AtomRefError, R],
](
    source: AtomRef[A],
    var capture: C,
    construction: EffectConstruction[AtomRefError, R],
) -> Effect[B, AtomRefError, R]:
    var weight: PositiveWeight
    try:
        weight = PositiveWeight(1)
    except error:
        return Effect[B, AtomRefError, R].from_result_once_with_storage(
            construction, .failure(AtomRefError.admission(error^))
        )
    try:
        var memory = construction.memory().try_clone()
        var acquire = source._mutation.acquire[R](weight, memory)
        var mapped = acquire^.map_error_with_storage[
            NoneType, AtomRefError, admission_error
        ](construction, None)
        var binding = ResourceBinding[
            NoneType,
            PreparedSemaphorePermit,
            AtomRefError,
            R,
            _Release,
            _release,
        ].new(mapped^, None, memory)
        if source._execution:
            return binding.use_with_storage[C, B, body](
                construction, capture^, source._execution.value().try_clone()
            )
        return binding.use_with[C, B, body, memory_error](capture^, memory)
    except error:
        return .construction_refused(construction, error^)


def set_source[
    A: Movable & Deinitable, R: HasMemory & Deinitable
](source: AtomRef[A], var next: A, mut construction: PreparedMemory) -> Effect[
    PublishReport, AtomRefError, R
]:
    try:
        var capture = _Set[A](
            source.try_clone(),
            construction.reserve[_Input[A]]()
            .initialize(_Input[A](next^))
            .share(),
            construction.try_clone(),
        )
        var selected = EffectConstruction[AtomRefError, R](
            construction.try_clone(), memory_error
        )
        return mutation_use[A, PublishReport, R, _Set[A], _set[A, R]](
            source, capture^, selected
        )
    except error:
        return .refused(error^, memory_error)


@fieldwise_init
struct _Dispose[A: Movable & Deinitable](Movable):
    var source: AtomRef[Self.A]
    var mode: PubSubShutdown
    var controls: PreparedMemory


def _remove[
    A: Movable & Deinitable, R: HasMemory
](capture: _Dispose[A], var unused: NoneType, mut env: R) -> Effect[
    NoneType, AtomRefError, R
]:
    try:
        var memory = capture.controls.try_clone()
        var program = capture.source._registry.remove_owned[R](
            capture.source._id.try_clone(), Optional(capture.source._owner)
        )
        var mapped = program^.map_error_with[
            NoneType, AtomRefError, registry_error, memory_error
        ](None, memory)
        return mapped^.map_with[NoneType, NoneType, _removed, memory_error](
            None, memory
        )
    except error:
        return .refused(error^, memory_error)


def _dispose[
    A: Movable & Deinitable, R: HasMemory
](
    capture: _Dispose[A],
    var permit: ResourceValue[PreparedSemaphorePermit],
    mut env: R,
) -> Effect[NoneType, AtomRefError, R]:
    try:
        var memory = capture.controls.try_clone()
        var selected = EffectConstruction[PubSubError, R](
            memory.try_clone(), pubsub_memory
        )
        var shutdown = capture.source._value.shutdown[R](capture.mode, selected)
        var mapped = shutdown^.map_error_with[
            NoneType, AtomRefError, publication_error, memory_error
        ](None, memory)
        var result = mapped^.bind_with[
            _Dispose[A], NoneType, _remove[A, R], memory_error
        ](
            _Dispose[A](
                capture.source.try_clone(), capture.mode, memory.try_clone()
            ),
            memory,
        )
        return result^.uninterruptible(memory)
    except error:
        return .refused(error^, memory_error)


def dispose_source[
    A: Movable & Deinitable, R: HasMemory & Deinitable
](
    source: AtomRef[A], mode: PubSubShutdown, mut construction: PreparedMemory
) -> Effect[NoneType, AtomRefError, R]:
    try:
        var capture = _Dispose[A](
            source.try_clone(), mode, construction.try_clone()
        )
        var selected = EffectConstruction[AtomRefError, R](
            construction.try_clone(), memory_error
        )
        return mutation_use[A, NoneType, R, _Dispose[A], _dispose[A, R]](
            source, capture^, selected
        )
    except error:
        return .refused(error^, memory_error)


@fieldwise_init
struct _AdmissionCallback[Error: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var apply: def(NoneType, var SemaphoreError) thin -> Self.Error

    @staticmethod
    @inline(.always)
    def audit_capture():
        # This is a thin program address; captured application state is not
        # representable by its declared function type.
        require_owned_capture[Self.Error]()


struct _MappedRelease[Error: Movable & Deinitable](
    PendingOperation, UnsafeAuditedCapture
):
    comptime A = NoneType
    comptime E = FailureReason[Self.Error]
    var permit: Optional[PreparedSemaphorePermit]
    var map_admission: def(NoneType, var SemaphoreError) thin -> Self.Error

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[PreparedSemaphorePermit]()
        require_owned_capture[Self.Error]()

    def __init__(
        out self,
        var permit: PreparedSemaphorePermit,
        map_admission: def(NoneType, var SemaphoreError) thin -> Self.Error,
    ):
        self.permit = permit^
        self.map_admission = map_admission

    def cancelled(self) -> Self.E:
        return .interrupted()

    def driver_lost(self) -> Self.E:
        return .defected(Defect.library(LibraryDefect.RunDriverDropped))

    def settle_driver_loss(mut self) -> Self.E:
        if self.permit:
            var permit = self.permit.take()
            try:
                _ = permit.release_now()
            except error:
                return .expected(self.map_admission(None, error^))
        return self.driver_lost()

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Exit[NoneType, Self.Error]]:
        if not self.permit:
            return None
        var permit = self.permit.take()
        try:
            _ = permit.release_now()
            return Exit[NoneType, Self.Error].success(None)
        except error:
            return Exit[NoneType, Self.Error].failure(
                .expected(self.map_admission(None, error^))
            )


def _mapped_release[
    E: Movable & Deinitable
](
    capture: _AdmissionCallback[E],
    var permit: PreparedSemaphorePermit,
    primary: PrimaryOutcome[E],
) raises FailureReason[E] -> _MappedRelease[E]:
    return _MappedRelease[E](permit^, capture.apply)


@fieldwise_init
struct _RuntimeBody[
    C: Movable & Deinitable,
    B: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
](Movable, UnsafeAuditedCapture):
    var capture: Self.C
    var body: def(
        Self.C, var ResourceValue[PreparedSemaphorePermit], mut Self.R
    ) thin -> Effect[Self.B, Self.E, Self.R]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.C]()
        require_owned_capture[Self.B]()
        require_owned_capture[Self.E]()
        # body is a thin typed program address, not an erased closure owner.


def _invoke_runtime_body[
    C: Movable & Deinitable,
    B: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
](
    capture: _RuntimeBody[C, B, E, R],
    var permit: ResourceValue[PreparedSemaphorePermit],
    mut env: R,
) -> Effect[B, E, R]:
    return capture.body(capture.capture, permit^, env)


def mutation_use_mapped[
    A: Movable & Deinitable,
    B: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    C: Movable & Deinitable,
    body: def(
        C, var ResourceValue[PreparedSemaphorePermit], mut R
    ) thin -> Effect[B, E, R],
    map_admission: def(NoneType, var SemaphoreError) thin -> E,
    on_memory: def(MemoryError) thin -> E,
](
    source: AtomRef[A], var capture: C, construction: EffectConstruction[E, R]
) -> Effect[B, E, R]:
    var weight: PositiveWeight
    try:
        weight = PositiveWeight(1)
    except error:
        return Effect[B, E, R].from_result_once_with_storage(
            construction, .failure(map_admission(None, error^))
        )
    try:
        var memory = construction.memory().try_clone()
        var acquire = source._mutation.acquire[R](weight, memory)
        var mapped = acquire^.map_error_with_storage[
            NoneType, E, map_admission
        ](construction, None)
        comptime Release = _MappedRelease[E]
        comptime Call = _RuntimeBody[C, B, E, R]
        var binding = ResourceBinding[
            _AdmissionCallback[E],
            PreparedSemaphorePermit,
            E,
            R,
            Release,
            _mapped_release[E],
        ].new(mapped^, _AdmissionCallback[E](map_admission), memory)
        return binding.use_with[
            Call, B, _invoke_runtime_body[C, B, E, R], on_memory
        ](Call(capture^, body), memory)
    except error:
        return .construction_refused(construction, error^)


def _removed(unused: NoneType, var removed: Bool) -> NoneType:
    return None
