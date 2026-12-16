"""Supplied typed RPC codecs expose the existing validated replica exporter."""
from .types import ReplicaId, JournalStream, JournalCursor
from .event_log_remote import (
    EventReplicator,
    ReplicaExport,
    ReplicaExportError,
    ReplicaLimit,
)
from .provider import HasEventJournal
from ..rpc.typed_operation import RpcOperation
from ..rpc.typed_handler import RpcHandler
from ..core.computation import Effect, EffectConstruction, HasMemory
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..memory.storage import MemoryError


@fieldwise_init
struct ReplicaReadRequest(Movable, UnsafeAuditedCapture):
    var source: ReplicaId
    var stream: JournalStream
    var after: JournalCursor
    var limit: ReplicaLimit

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[ReplicaId]()
        require_owned_capture[JournalStream]()

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.source.try_clone(),
            self.stream.try_clone(),
            self.after,
            self.limit,
        )

    def into_parts(
        deinit self,
    ) -> Tuple[ReplicaId, JournalStream, JournalCursor, ReplicaLimit]:
        return self.source^, self.stream^, self.after, self.limit


@fieldwise_init
struct _Export[R: HasMemory & HasEventJournal](
    Movable,
    def(
        var ReplicaReadRequest,
    ) -> Effect[ReplicaExport, ReplicaExportError[R.Journal.Error], R],
):
    var construction: EffectConstruction[
        ReplicaExportError[Self.R.Journal.Error], Self.R
    ]

    def __call__(
        self, var request: ReplicaReadRequest
    ) -> Effect[
        ReplicaExport, ReplicaExportError[Self.R.Journal.Error], Self.R
    ]:
        var source, stream, after, limit = request^.into_parts()
        return EventReplicator.export[Self.R](
            self.construction, source^, stream^, after, limit
        )


struct EventLogRpc:
    @staticmethod
    def export_handler[
        R: HasMemory & HasEventJournal
    ](
        var operation: RpcOperation[
            ReplicaReadRequest,
            ReplicaExport,
            ReplicaExportError[R.Journal.Error],
        ],
        construction: EffectConstruction[
            ReplicaExportError[R.Journal.Error], R
        ],
    ) raises MemoryError -> RpcHandler[
        ReplicaReadRequest,
        ReplicaExport,
        ReplicaExportError[R.Journal.Error],
        R,
    ]:
        return RpcHandler[
            ReplicaReadRequest,
            ReplicaExport,
            ReplicaExportError[R.Journal.Error],
            R,
        ].new(
            operation^,
            _Export[R](construction.try_clone()),
            construction.memory(),
        )


from .event_log_remote import (
    ReplicaBatch,
    ReplicaSync,
    ReplicaSyncError,
    ReplicaImportPermit,
)
from .replica_cursor import HasReplicaCursorStore
from ..core.outcome import Outcome

comptime ReplicaRpcOperation[
    R: HasMemory & HasEventJournal & HasReplicaCursorStore
] = RpcOperation[
    ReplicaBatch, ReplicaSync, ReplicaSyncError[R.Journal.Error, R.Store.Error]
]
comptime ReplicaRpcHandler[
    R: HasMemory & HasEventJournal & HasReplicaCursorStore
] = RpcHandler[
    ReplicaBatch,
    ReplicaSync,
    ReplicaSyncError[R.Journal.Error, R.Store.Error],
    R,
]


def _sync_identity[
    J: Movable & Deinitable, C: Movable & Deinitable
](var error: ReplicaSyncError[J, C]) -> ReplicaSyncError[J, C]:
    return error^


@fieldwise_init
struct _Import[
    R: HasMemory & HasEventJournal & HasReplicaCursorStore,
    F: def(ReplicaBatch) -> Outcome[
        ReplicaImportPermit, ReplicaSyncError[R.Journal.Error, R.Store.Error]
    ],
](
    Movable,
    def(
        var ReplicaBatch,
    ) -> Effect[
        ReplicaSync, ReplicaSyncError[R.Journal.Error, R.Store.Error], R
    ],
):
    var authorize: Self.F
    var construction: EffectConstruction[
        ReplicaSyncError[Self.R.Journal.Error, Self.R.Store.Error], Self.R
    ]

    def __call__(
        self, var batch: ReplicaBatch
    ) -> Effect[
        ReplicaSync,
        ReplicaSyncError[Self.R.Journal.Error, Self.R.Store.Error],
        Self.R,
    ]:
        comptime Error = ReplicaSyncError[
            Self.R.Journal.Error, Self.R.Store.Error
        ]
        # The caller's authorization sees the borrowed validated batch before
        # constructing any journal or cursor-store access.
        var permitted = self.authorize(batch)
        var permit: ReplicaImportPermit
        try:
            permit = permitted^.take()
        except error:
            return .from_result_once_with_storage(
                self.construction, Outcome[ReplicaSync, Error].failure(error^)
            )
        return EventReplicator.import_and_ack_mapped[
            Self.R,
            Error,
            _sync_identity[Self.R.Journal.Error, Self.R.Store.Error],
        ](self.construction, batch^, permit^)


__extension EventLogRpc:
    @staticmethod
    def handler[
        R: HasMemory & HasEventJournal & HasReplicaCursorStore,
        F: def(ReplicaBatch) -> Outcome[
            ReplicaImportPermit,
            ReplicaSyncError[R.Journal.Error, R.Store.Error],
        ],
    ](
        var operation: ReplicaRpcOperation[R],
        var authorize: F,
        construction: EffectConstruction[
            ReplicaSyncError[R.Journal.Error, R.Store.Error], R
        ],
    ) raises MemoryError -> ReplicaRpcHandler[R]:
        return ReplicaRpcHandler[R].new(
            operation^,
            _Import[R, F](authorize^, construction.try_clone()),
            construction.memory(),
        )
