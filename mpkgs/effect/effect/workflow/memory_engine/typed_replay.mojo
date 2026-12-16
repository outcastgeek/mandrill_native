"""Owned typed snapshots reconstruct through the ordinary canonical replay path."""
from ...core.encoded import EncodedValue
from ...core.identity import _ErasedIdentity
from ...memory.storage import PreparedMemory, MemoryError
from ...memory.buffer import PreparedValues
from ...time.duration import UtcMillis
from ..typed import WorkflowRegistration
from ..snapshot import WorkflowSnapshot
from ..types import StoredWorkflowRegistration as _Registration, WorkflowError
from ..history import StoredWorkflowSnapshot as _Snapshot
from ..journal.migration import WorkflowReplayPolicy, WorkflowMigration
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from .runtime import MemoryWorkflowEngine
from .replay import from_registered_snapshots


@fieldwise_init
struct _TypedTransform[
    B: EncodedValue,
    F: def(var WorkflowSnapshot[B]) raises WorkflowError -> WorkflowSnapshot[B],
](
    Movable,
    UnsafeAuditedCapture,
    def(
        var _Snapshot[_ErasedIdentity, B]
    ) raises WorkflowError -> _Snapshot[_ErasedIdentity, B],
):
    var transform: Self.F
    var memory: PreparedMemory

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.F]()
        require_owned_capture[PreparedMemory]()

    def __call__(
        self, var snapshot: _Snapshot[_ErasedIdentity, Self.B]
    ) raises WorkflowError -> _Snapshot[_ErasedIdentity, Self.B]:
        var typed = WorkflowSnapshot[Self.B]._from_raw(snapshot^, self.memory)
        return self.transform(typed^)._erase(self.memory)


@fieldwise_init
struct TypedWorkflowMigration[B: EncodedValue](Movable):
    var _raw: WorkflowMigration[_ErasedIdentity, Self.B]

    @staticmethod
    def new[
        F: def(
            var WorkflowSnapshot[Self.B]
        ) raises WorkflowError -> WorkflowSnapshot[Self.B]
    ](
        var source: WorkflowRegistration[Self.B],
        var target: WorkflowRegistration[Self.B],
        var transform: F,
        memory: PreparedMemory,
    ) raises MemoryError -> Self:
        var adapter = _TypedTransform[Self.B, F](transform^, memory.try_clone())
        return Self(
            WorkflowMigration[_ErasedIdentity, Self.B].new(
                source^._erase(), target^._erase(), adapter^, memory
            )
        )

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._raw.try_clone())

    def _erase(deinit self) -> WorkflowMigration[_ErasedIdentity, Self.B]:
        return self._raw^


@fieldwise_init
struct TypedWorkflowReplayPolicy[B: EncodedValue](Movable):
    var _raw: WorkflowReplayPolicy[_ErasedIdentity, Self.B]

    @staticmethod
    def strict() -> Self:
        return Self(WorkflowReplayPolicy[_ErasedIdentity, Self.B].strict())

    @staticmethod
    def migrate(
        var migrations: PreparedValues[TypedWorkflowMigration[Self.B]],
        memory: PreparedMemory,
    ) raises MemoryError -> Self:
        var raw = PreparedValues[WorkflowMigration[_ErasedIdentity, Self.B]](
            memory, len(migrations)
        )
        while case .some(var migration) = migrations.pop_front():
            raw._unsafe_append_reserved(migration^._erase())
        return Self(
            WorkflowReplayPolicy[_ErasedIdentity, Self.B].migrate(raw^, memory)
        )


def restore_memory_workflow[
    B: EncodedValue
](
    var registrations: PreparedValues[WorkflowRegistration[B]],
    var snapshots: PreparedValues[WorkflowSnapshot[B]],
    memory: PreparedMemory,
    policy: TypedWorkflowReplayPolicy[B] = TypedWorkflowReplayPolicy[
        B
    ].strict(),
    now: Optional[UtcMillis] = None,
) raises WorkflowError -> MemoryWorkflowEngine[_ErasedIdentity, B]:
    var raw_registrations: PreparedValues[_Registration[_ErasedIdentity, B]]
    var raw_snapshots: PreparedValues[_Snapshot[_ErasedIdentity, B]]
    try:
        raw_registrations = PreparedValues[_Registration[_ErasedIdentity, B]](
            memory, len(registrations)
        )
        raw_snapshots = PreparedValues[_Snapshot[_ErasedIdentity, B]](
            memory, len(snapshots)
        )
    except error:
        raise WorkflowError.from_memory(error)
    while case .some(var registration) = registrations.pop_front():
        raw_registrations._unsafe_append_reserved(registration^._erase())
    while case .some(var snapshot) = snapshots.pop_front():
        raw_snapshots._unsafe_append_reserved(snapshot^._erase(memory))
    return from_registered_snapshots(
        raw_registrations.as_span(),
        raw_snapshots.as_span(),
        memory,
        policy._raw,
        now,
    )
