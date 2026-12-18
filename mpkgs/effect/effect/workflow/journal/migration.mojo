"""Explicit compatibility migrations with R-owned, constructor-paired callbacks."""
from ..types import (
    WorkflowStoredValue,
    StoredWorkflowRegistration as WorkflowRegistration,
    WorkflowError,
)
from ..history import StoredWorkflowSnapshot as WorkflowSnapshot, _Record
from ...memory.storage import (
    PreparedMemory,
    MemoryError,
    SharedSlot,
    SharedErasedLease,
)
from ...memory.buffer import PreparedValues
from ...core.capture import UnsafeAuditedCapture, require_owned_capture


def _clone_values[
    T: _Record
](
    values: PreparedValues[T], memory: PreparedMemory
) raises MemoryError -> PreparedValues[T]:
    var result = PreparedValues[T](memory, len(values))
    for i in range(len(values)):
        result.append(values._unsafe_at(i).try_clone())
    return result^


def clone_snapshot[
    K: WorkflowStoredValue, B: WorkflowStoredValue
](
    snapshot: WorkflowSnapshot[K, B], memory: PreparedMemory
) raises MemoryError -> WorkflowSnapshot[K, B]:
    return WorkflowSnapshot[K, B](
        snapshot.head(),
        _clone_values(snapshot.activities, memory),
        _clone_values(snapshot.children, memory),
        _clone_values(snapshot.signals, memory),
        _clone_values(snapshot.compensations, memory),
        _clone_values(snapshot.races, memory),
    )


def _invoke[
    K: WorkflowStoredValue,
    B: WorkflowStoredValue,
    F: def(var WorkflowSnapshot[K, B]) raises WorkflowError -> WorkflowSnapshot[
        K, B
    ],
](
    pointer: Pointer[UInt8, MutUnsafeUntrackedOrigin],
    var snapshot: WorkflowSnapshot[K, B],
) raises WorkflowError -> WorkflowSnapshot[K, B]:
    # The only constructor installs this thunk together with the exact F owner.
    return pointer.unsafe_bitcast[F]()[].__call__(snapshot^)


@fieldwise_init
struct WorkflowMigration[K: WorkflowStoredValue, B: WorkflowStoredValue](
    Movable, UnsafeAuditedCapture
):
    var source: WorkflowRegistration[Self.K, Self.B]
    var target: WorkflowRegistration[Self.K, Self.B]
    var _owner: SharedErasedLease
    var _invoke: def(
        Pointer[UInt8, MutUnsafeUntrackedOrigin], var WorkflowSnapshot[Self.K, Self.B]
    ) thin raises WorkflowError -> WorkflowSnapshot[Self.K, Self.B]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.K]()
        require_owned_capture[Self.B]()

    @staticmethod
    def new[
        F: def(
            var WorkflowSnapshot[Self.K, Self.B]
        ) raises WorkflowError -> WorkflowSnapshot[Self.K, Self.B]
    ](
        var source: WorkflowRegistration[Self.K, Self.B],
        var target: WorkflowRegistration[Self.K, Self.B],
        var transform: F,
        memory: PreparedMemory,
    ) raises MemoryError -> Self:
        require_owned_capture[F]()
        var owner = memory.reserve[F]().initialize(transform^).erase().share()
        return Self(source^, target^, owner^, _invoke[Self.K, Self.B, F])

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            WorkflowRegistration(
                self.source.identity.try_clone(),
                self.source.version,
                self.source.compatibility.try_clone(),
            ),
            WorkflowRegistration(
                self.target.identity.try_clone(),
                self.target.version,
                self.target.compatibility.try_clone(),
            ),
            self._owner.try_clone(),
            self._invoke,
        )


@fieldwise_init
struct WorkflowReplayPolicy[K: WorkflowStoredValue, B: WorkflowStoredValue](
    Movable
):
    var _migrations: Optional[
        SharedSlot[PreparedValues[WorkflowMigration[Self.K, Self.B]]]
    ]

    @staticmethod
    def strict() -> Self:
        return Self(None)

    @staticmethod
    def migrate(
        var migrations: PreparedValues[WorkflowMigration[Self.K, Self.B]],
        memory: PreparedMemory,
    ) raises MemoryError -> Self:
        return Self(
            memory.reserve[PreparedValues[WorkflowMigration[Self.K, Self.B]]]()
            .initialize(migrations^)
            .share()
        )

    def validate(
        self,
        registrations: Span[mut=False, WorkflowRegistration[Self.K, Self.B], _],
    ) raises WorkflowError:
        if not self._migrations:
            return
        ref migrations = self._migrations.value().value()
        for i in range(len(migrations)):
            ref migration = migrations._unsafe_at(i)
            for j in range(i):
                ref prior = migrations._unsafe_at(j).source
                if (
                    prior.version == migration.source.version
                    and prior.identity.equals(migration.source.identity)
                    and prior.compatibility.equals(
                        migration.source.compatibility
                    )
                ):
                    raise WorkflowError(WorkflowError.MigrationConflict)
            var found = False
            for j in range(len(registrations)):
                ref target = registrations[j]
                if (
                    target.version == migration.target.version
                    and target.identity.equals(migration.target.identity)
                    and target.compatibility.equals(
                        migration.target.compatibility
                    )
                ):
                    found = True
            if not found:
                raise WorkflowError(WorkflowError.DefinitionMismatch)

    def apply(
        self, snapshot: WorkflowSnapshot[Self.K, Self.B], memory: PreparedMemory
    ) raises WorkflowError -> WorkflowSnapshot[Self.K, Self.B]:
        if self._migrations:
            ref migrations = self._migrations.value().value()
            for i in range(len(migrations)):
                ref migration = migrations._unsafe_at(i)
                ref source = migration.source
                ref header = snapshot.header
                if (
                    source.version != header.handle.version
                    or not source.identity.equals(header.handle.definition)
                    or not source.compatibility.equals(header.compatibility)
                ):
                    continue
                var input: WorkflowSnapshot[Self.K, Self.B]
                try:
                    input = clone_snapshot(snapshot, memory)
                except error:
                    raise WorkflowError.from_memory(error)
                var result = migration._invoke(
                    migration._owner._unsafe_data(), input^
                )
                ref target = migration.target
                if (
                    not result.header.handle.run.equals(header.handle.run)
                    or not result.header.handle.definition.equals(
                        target.identity
                    )
                    or result.header.handle.version != target.version
                    or not result.header.compatibility.equals(
                        target.compatibility
                    )
                ):
                    raise WorkflowError(WorkflowError.MigrationConflict)
                return result^
        raise WorkflowError(WorkflowError.DefinitionMismatch)
