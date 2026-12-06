"""Owned, role-distinct Workflow wait conditions and wake reasons."""
from std.utils import Variant
from ..core.identity import _ErasedIdentity
from ..memory.storage import MemoryError
from ..time.duration import UtcMillis
from .identity import (
    WorkflowRunId,
    WorkflowSignalId,
    WorkflowDeadlineId,
    WorkflowVersion,
)
from .types import (
    WorkflowError,
    StoredWorkflowWait as _Wait,
    StoredWorkflowWakeReason as _Wake,
    StoredRecordedDeadline as _Deadline,
)


@fieldwise_init
struct SignalCondition(Movable):
    var identity: WorkflowSignalId
    var version: WorkflowVersion

    def into_identity(deinit self) -> WorkflowSignalId:
        return self.identity^


@fieldwise_init
struct RecordedDeadline(Movable):
    var identity: WorkflowDeadlineId
    var at: UtcMillis

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.identity.try_clone(), self.at)

    @staticmethod
    def _from_raw(
        var value: _Deadline[_ErasedIdentity],
    ) raises WorkflowError -> Self:
        var identity, at = value^.into_parts()
        try:
            return Self(
                identity^.into_stable[WorkflowDeadlineId.RoleType, 5](), at
            )
        except error:
            raise WorkflowError(WorkflowError.InvalidIdentity)

    def _erase(deinit self) -> _Deadline[_ErasedIdentity]:
        var at = self.at
        return _Deadline(
            _ErasedIdentity.from_stable[WorkflowDeadlineId.RoleType, 5](
                self.identity^
            ),
            at,
        )


struct WorkflowWait(Movable):
    var _arm: Variant[SignalCondition, RecordedDeadline, WorkflowRunId]

    def __init__(
        out self,
        var value: Variant[SignalCondition, RecordedDeadline, WorkflowRunId],
    ):
        self._arm = value^

    @staticmethod
    def signal(
        var identity: WorkflowSignalId, version: WorkflowVersion
    ) -> Self:
        return Self(
            Variant[SignalCondition, RecordedDeadline, WorkflowRunId](
                SignalCondition(identity^, version)
            )
        )

    @staticmethod
    def deadline(var value: RecordedDeadline) -> Self:
        return Self(
            Variant[SignalCondition, RecordedDeadline, WorkflowRunId](value^)
        )

    @staticmethod
    def child(var identity: WorkflowRunId) -> Self:
        return Self(
            Variant[SignalCondition, RecordedDeadline, WorkflowRunId](identity^)
        )

    def into_arm(
        deinit self,
    ) -> Variant[SignalCondition, RecordedDeadline, WorkflowRunId]:
        return self._arm^

    def is_signal(self) -> Bool:
        return self._arm.isa[SignalCondition]()

    def is_deadline(self) -> Bool:
        return self._arm.isa[RecordedDeadline]()

    def is_child(self) -> Bool:
        return self._arm.isa[WorkflowRunId]()

    def visit[
        B: Movable,
        FS: def(SignalCondition) -> B,
        FD: def(RecordedDeadline) -> B,
        FC: def(WorkflowRunId) -> B,
    ](self, signal: FS, deadline: FD, child: FC) -> B:
        if self.is_signal():
            return signal(self._arm[SignalCondition])
        if self.is_deadline():
            return deadline(self._arm[RecordedDeadline])
        return child(self._arm[WorkflowRunId])

    def try_clone(self) raises MemoryError -> Self:
        if self.is_signal():
            ref value = self._arm[SignalCondition]
            return Self.signal(value.identity.try_clone(), value.version)
        if self.is_deadline():
            ref value = self._arm[RecordedDeadline]
            return Self.deadline(
                RecordedDeadline(value.identity.try_clone(), value.at)
            )
        return Self.child(self._arm[WorkflowRunId].try_clone())

    @staticmethod
    def _from_raw(
        var value: _Wait[_ErasedIdentity],
    ) raises WorkflowError -> Self:
        var kind, identity, version, at = value^.into_parts()
        if kind == 0:
            if version <= 0 or version > Int(UInt32.max):
                raise WorkflowError(WorkflowError.InvalidIdentity)
            var typed_version = WorkflowVersion(UInt32(version))
            try:
                var signal = (
                    identity^.into_stable[WorkflowSignalId.RoleType, 4]()
                )
                return Self.signal(signal^, typed_version)
            except error:
                raise WorkflowError(WorkflowError.InvalidIdentity)
        if kind == 1:
            try:
                var deadline = (
                    identity^.into_stable[WorkflowDeadlineId.RoleType, 5]()
                )
                return Self.deadline(
                    RecordedDeadline(deadline^, UtcMillis(Int64(at)))
                )
            except error:
                raise WorkflowError(WorkflowError.InvalidIdentity)
        if kind == 2:
            try:
                return Self.child(
                    identity^.into_stable[WorkflowRunId.RoleType, 1]()
                )
            except error:
                raise WorkflowError(WorkflowError.InvalidIdentity)
        raise WorkflowError(WorkflowError.InvalidTransition)

    def _into_wake(deinit self) -> WorkflowWakeReason:
        if self.is_signal():
            var value = self._arm^.unwrap[SignalCondition]()
            return WorkflowWakeReason(
                Variant[
                    WorkflowSignalId, RecordedDeadline, WorkflowRunId, NoneType
                ](value^.into_identity())
            )
        if self.is_deadline():
            return WorkflowWakeReason(
                Variant[
                    WorkflowSignalId, RecordedDeadline, WorkflowRunId, NoneType
                ](self._arm^.unwrap[RecordedDeadline]())
            )
        return WorkflowWakeReason(
            Variant[
                WorkflowSignalId, RecordedDeadline, WorkflowRunId, NoneType
            ](self._arm^.unwrap[WorkflowRunId]())
        )


struct WorkflowWakeReason(Movable):
    var _arm: Variant[
        WorkflowSignalId, RecordedDeadline, WorkflowRunId, NoneType
    ]

    def __init__(
        out self,
        var value: Variant[
            WorkflowSignalId, RecordedDeadline, WorkflowRunId, NoneType
        ],
    ):
        self._arm = value^

    @staticmethod
    def manual() -> Self:
        return Self(
            Variant[
                WorkflowSignalId, RecordedDeadline, WorkflowRunId, NoneType
            ](NoneType())
        )

    def into_arm(
        deinit self,
    ) -> Variant[WorkflowSignalId, RecordedDeadline, WorkflowRunId, NoneType]:
        return self._arm^

    def is_signal(self) -> Bool:
        return self._arm.isa[WorkflowSignalId]()

    def is_deadline(self) -> Bool:
        return self._arm.isa[RecordedDeadline]()

    def is_child(self) -> Bool:
        return self._arm.isa[WorkflowRunId]()

    def is_manual(self) -> Bool:
        return self._arm.isa[NoneType]()

    def visit[
        B: Movable,
        FS: def(WorkflowSignalId) -> B,
        FD: def(RecordedDeadline) -> B,
        FC: def(WorkflowRunId) -> B,
        FM: def() -> B,
    ](self, signal: FS, deadline: FD, child: FC, manual: FM) -> B:
        if self.is_signal():
            return signal(self._arm[WorkflowSignalId])
        if self.is_deadline():
            return deadline(self._arm[RecordedDeadline])
        if self.is_child():
            return child(self._arm[WorkflowRunId])
        return manual()

    def try_clone(self) raises MemoryError -> Self:
        if self.is_signal():
            return Self(
                Variant[
                    WorkflowSignalId, RecordedDeadline, WorkflowRunId, NoneType
                ](self._arm[WorkflowSignalId].try_clone())
            )
        if self.is_deadline():
            ref value = self._arm[RecordedDeadline]
            return WorkflowWait.deadline(
                RecordedDeadline(value.identity.try_clone(), value.at)
            )._into_wake()
        if self.is_child():
            return WorkflowWait.child(
                self._arm[WorkflowRunId].try_clone()
            )._into_wake()
        return Self.manual()

    @staticmethod
    def _from_raw(
        var value: _Wake[_ErasedIdentity],
    ) raises WorkflowError -> Self:
        var kind, identity, version, at = value^.into_parts()
        if kind == 3:
            if identity:
                raise WorkflowError(WorkflowError.InvalidIdentity)
            return Self.manual()
        if not identity:
            raise WorkflowError(WorkflowError.InvalidIdentity)
        return WorkflowWait._from_raw(
            _Wait(kind, identity.take(), version, at)
        )._into_wake()
