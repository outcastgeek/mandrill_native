"""Bounded replica encoding composed with the selected protection provider."""
from std.utils import Variant
from std.utils.lock import BlockingSpinLock, BlockingScopedLock
from .replica_protection import (
    ReplicaSessionId,
    ProtectedReplicaPayload,
    HasReplicaProtection,
    seal_program,
    replica_bytes,
)
from .event_log_remote import ReplicaBatch
from .types import JournalCursor
from ..core.computation import Effect, EffectConstruction, HasMemory, Exit
from ..core.outcome import Outcome, FailureReason
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..memory.storage import PreparedMemory, MemoryError, SharedSlot
from ..schema.codec_parts.boxed import BoxedPureCodec
from ..schema.json import JsonValue
from ..schema.context import ParsePolicy
from ..schema.issue import SchemaIssue
from ..schema.validation import check_json_limits
from ..schema.owned_writer import JsonWriter
from ..schema.writer import JsonWriterPolicy


@fieldwise_init
struct _Detail[T: Movable & Deinitable, tag: Int](Movable):
    var value: Self.T


@fieldwise_init
struct _Marker[tag: Int](ImplicitlyCopyable):
    pass


@fieldwise_init
struct ReplicaTransferError[P: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var _arm: Variant[
        _Detail[SchemaIssue, 0], _Detail[Self.P, 1], _Marker[2], _Marker[3]
    ]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[SchemaIssue]()
        require_owned_capture[Self.P]()

    @staticmethod
    def schema(var issue: SchemaIssue) -> Self:
        return Self(_Detail[SchemaIssue, 0](issue^))

    @staticmethod
    def protection(var error: Self.P) -> Self:
        return Self(_Detail[Self.P, 1](error^))

    @staticmethod
    def session_mismatch() -> Self:
        return Self(_Marker[2]())

    @staticmethod
    def input_consumed() -> Self:
        return Self(_Marker[3]())

    @staticmethod
    def memory(error: MemoryError) -> Self:
        return Self.schema(SchemaIssue.backing(error))

    def kind(self) -> Int:
        if self._arm.isa[_Detail[SchemaIssue, 0]]():
            return 0
        if self._arm.isa[_Detail[Self.P, 1]]():
            return 1
        if self._arm.isa[_Marker[2]]():
            return 2
        return 3

    def into_parts(
        deinit self,
    ) -> Variant[
        _Detail[SchemaIssue, 0], _Detail[Self.P, 1], _Marker[2], _Marker[3]
    ]:
        return self._arm^


@fieldwise_init
struct _Payload(Movable):
    var payload: ProtectedReplicaPayload
    var has_more: Bool

    def into_parts(deinit self) -> Tuple[ProtectedReplicaPayload, Bool]:
        return self.payload^, self.has_more


@fieldwise_init
struct _Boundary[tag: Int](ImplicitlyCopyable):
    var cursor: JournalCursor


@fieldwise_init
struct ProtectedReplicaExport(Movable, UnsafeAuditedCapture):
    var _arm: Variant[_Payload, _Boundary[1], _Boundary[2]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[ProtectedReplicaPayload]()

    @staticmethod
    def payload(var payload: ProtectedReplicaPayload, has_more: Bool) -> Self:
        return Self(_Payload(payload^, has_more))

    @staticmethod
    def history_truncated(first_available: JournalCursor) -> Self:
        return Self(_Boundary[1](first_available))

    @staticmethod
    def cursor_ahead(head: JournalCursor) -> Self:
        return Self(_Boundary[2](head))

    def is_payload(self) -> Bool:
        return self._arm.isa[_Payload]()

    def first_available(self) -> Optional[JournalCursor]:
        if self._arm.isa[_Boundary[1]]():
            return self._arm[_Boundary[1]].cursor
        return None

    def head(self) -> Optional[JournalCursor]:
        if self._arm.isa[_Boundary[2]]():
            return self._arm[_Boundary[2]].cursor
        return None

    def take_payload(
        deinit self,
    ) -> Optional[Tuple[ProtectedReplicaPayload, Bool]]:
        if not self.is_payload():
            return None
        return self._arm^.unwrap[_Payload]().into_parts()


struct _BatchInput(Movable, UnsafeAuditedCapture):
    var gate: BlockingSpinLock
    var batch: Optional[ReplicaBatch]

    def __init__(out self, var batch: ReplicaBatch):
        self.gate = BlockingSpinLock()
        self.batch = batch^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[ReplicaBatch]()


@fieldwise_init
struct _Seal[P: Movable & Deinitable, R: HasMemory](
    Movable, UnsafeAuditedCapture
):
    var codec: BoxedPureCodec[ReplicaBatch, JsonValue]
    var policy: ParsePolicy
    var batch: SharedSlot[_BatchInput]
    var session: ReplicaSessionId
    var construction: EffectConstruction[ReplicaTransferError[Self.P], Self.R]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.P]()
        require_owned_capture[ReplicaBatch]()
        require_owned_capture[ReplicaSessionId]()

    @staticmethod
    def encode(
        capture: Self, mut env: Self.R
    ) -> Outcome[EncodedBytes, ReplicaTransferError[Self.P]]:
        var batch: Optional[ReplicaBatch] = None
        var pointer = capture.batch._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=pointer[].gate)):
            if pointer[].batch:
                batch = pointer[].batch.take()
        if not batch:
            return .failure(ReplicaTransferError[Self.P].input_consumed())
        var bytes: EncodingBytes
        try:
            var encoded = capture.codec.encode_ref(batch.value())
            check_json_limits(encoded, capture.policy)
            var writer = JsonWriter.new(
                JsonWriterPolicy(
                    capture.policy.limits.bytes, capture.policy.limits.depth
                ),
                capture.construction.memory(),
            )
            writer.tree(encoded)
            bytes = writer^.finish()
        except issue:
            return .failure(ReplicaTransferError[Self.P].schema(issue^))
        try:
            return .success(
                replica_bytes(bytes.as_slice(), capture.construction.memory())
            )
        except error:
            return .failure(
                ReplicaTransferError[Self.P].schema(SchemaIssue.backing(error))
            )


def _protection[
    P: Movable & Deinitable
](none: NoneType, var error: P) -> ReplicaTransferError[P]:
    return .protection(error^)


def _check[
    P: Movable & Deinitable
](expected: ReplicaSessionId, var payload: ProtectedReplicaPayload) -> Outcome[
    ProtectedReplicaPayload, ReplicaTransferError[P]
]:
    if payload.session != expected:
        return .failure(ReplicaTransferError[P].session_mismatch())
    return .success(payload^)


@fieldwise_init
struct _Check[P: Movable & Deinitable, R: HasMemory](Movable):
    var expected: ReplicaSessionId
    var construction: EffectConstruction[ReplicaTransferError[Self.P], Self.R]

    @staticmethod
    def apply(
        capture: Self, var payload: ProtectedReplicaPayload, mut env: Self.R
    ) -> Effect[ProtectedReplicaPayload, ReplicaTransferError[Self.P], Self.R]:
        return .from_result_once_with_storage(
            capture.construction, _check[Self.P](capture.expected, payload^)
        )


def _protect[
    R: HasMemory & HasReplicaProtection
](
    capture: _Seal[R.Protection.Error, R], var bytes: EncodedBytes, mut env: R
) -> Effect[
    ProtectedReplicaPayload, ReplicaTransferError[R.Protection.Error], R
]:
    comptime Error = ReplicaTransferError[R.Protection.Error]
    try:
        var expected = capture.session.try_clone()
        var session = capture.session.try_clone()
        var checked = _Check[R.Protection.Error, R](
            expected^, capture.construction.try_clone()
        )
        var source = seal_program[R](
            session^, bytes^, capture.construction.memory()
        )
        var mapped = source^.map_error_with_storage[
            NoneType, Error, _protection[R.Protection.Error]
        ](capture.construction, None)
        return mapped^.flat_map_with_storage[
            _Check[R.Protection.Error, R],
            ProtectedReplicaPayload,
            _Check[R.Protection.Error, R].apply,
        ](capture.construction, checked^)
    except error:
        return .construction_refused(capture.construction, error^)


@fieldwise_init
struct ProtectedReplicaTransfer(Movable, UnsafeAuditedCapture):
    var codec: BoxedPureCodec[ReplicaBatch, JsonValue]
    var policy: ParsePolicy

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[ReplicaBatch]()

    @staticmethod
    def new(
        var codec: BoxedPureCodec[ReplicaBatch, JsonValue], policy: ParsePolicy
    ) -> Self:
        return Self(codec^, policy)

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.codec.try_clone(), self.policy)

    def seal[
        R: HasMemory & HasReplicaProtection
    ](
        self,
        construction: EffectConstruction[
            ReplicaTransferError[R.Protection.Error], R
        ],
        var session: ReplicaSessionId,
        var batch: ReplicaBatch,
    ) -> Effect[
        ProtectedReplicaPayload, ReplicaTransferError[R.Protection.Error], R
    ]:
        comptime Capture = _Seal[R.Protection.Error, R]
        try:
            var owner = (
                construction.memory()
                .reserve[_BatchInput]()
                .initialize(_BatchInput(batch^))
                .share()
            )
            var capture = Capture(
                self.codec.try_clone(),
                self.policy,
                owner^,
                session^,
                construction.try_clone(),
            )
            var continuation = Capture(
                capture.codec.try_clone(),
                capture.policy,
                capture.batch.try_clone(),
                capture.session.try_clone(),
                construction.try_clone(),
            )
            var encoded = Effect[
                EncodedBytes, ReplicaTransferError[R.Protection.Error], R
            ]._leaf_with_storage[Capture, Capture.encode](
                construction, capture^
            )
            return encoded^.flat_map_with_storage[
                Capture, ProtectedReplicaPayload, _protect[R]
            ](construction, continuation^)
        except error:
            return .construction_refused(construction, error^)


from ..core.encoded import EncodedBytes
from ..encoding.owned import EncodingBytes

from .event_log_remote import (
    EventReplicator,
    ReplicaExport,
    ReplicaExportError,
    ReplicaLimit,
)
from .provider import HasEventJournal
from .types import ReplicaId, JournalStream


@fieldwise_init
struct ProtectedReplicaExportError[
    J: Movable & Deinitable, P: Movable & Deinitable
](Movable, UnsafeAuditedCapture):
    var _arm: Variant[
        _Detail[ReplicaExportError[Self.J], 0],
        _Detail[ReplicaTransferError[Self.P], 1],
    ]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[ReplicaExportError[Self.J]]()
        require_owned_capture[ReplicaTransferError[Self.P]]()

    @staticmethod
    def journal(var error: ReplicaExportError[Self.J]) -> Self:
        return Self(_Detail[ReplicaExportError[Self.J], 0](error^))

    @staticmethod
    def transfer(var error: ReplicaTransferError[Self.P]) -> Self:
        return Self(_Detail[ReplicaTransferError[Self.P], 1](error^))

    @staticmethod
    def memory(error: MemoryError) -> Self:
        return Self.transfer(ReplicaTransferError[Self.P].memory(error))

    def is_journal(self) -> Bool:
        return self._arm.isa[_Detail[ReplicaExportError[Self.J], 0]]()

    def into_parts(
        deinit self,
    ) -> Variant[
        _Detail[ReplicaExportError[Self.J], 0],
        _Detail[ReplicaTransferError[Self.P], 1],
    ]:
        return self._arm^


def _export_error[
    J: Movable & Deinitable, P: Movable & Deinitable
](var error: ReplicaExportError[J]) -> ProtectedReplicaExportError[J, P]:
    return .journal(error^)


def _transfer_error[
    J: Movable & Deinitable, P: Movable & Deinitable
](
    none: NoneType, var error: ReplicaTransferError[P]
) -> ProtectedReplicaExportError[J, P]:
    return .transfer(error^)


@fieldwise_init
struct _Export[R: HasMemory & HasEventJournal & HasReplicaProtection](Movable):
    var transfer: ProtectedReplicaTransfer
    var session: ReplicaSessionId
    var construction: EffectConstruction[
        ProtectedReplicaExportError[
            Self.R.Journal.Error, Self.R.Protection.Error
        ],
        Self.R,
    ]


@fieldwise_init
struct _HasMore(ImplicitlyCopyable):
    var value: Bool


def _payload(
    has_more: _HasMore, var payload: ProtectedReplicaPayload
) -> ProtectedReplicaExport:
    return ProtectedReplicaExport.payload(payload^, has_more.value)


def _page[
    R: HasMemory & HasEventJournal & HasReplicaProtection
](capture: _Export[R], var page: ReplicaExport, mut env: R) -> Effect[
    ProtectedReplicaExport,
    ProtectedReplicaExportError[R.Journal.Error, R.Protection.Error],
    R,
]:
    comptime Error = ProtectedReplicaExportError[
        R.Journal.Error, R.Protection.Error
    ]
    if not page.is_batch():
        var boundary = page.boundary()
        if page.is_history_truncated():
            return .from_result_once_with_storage(
                capture.construction,
                Outcome[ProtectedReplicaExport, Error].success(
                    ProtectedReplicaExport.history_truncated(boundary.take())
                ),
            )
        return .from_result_once_with_storage(
            capture.construction,
            Outcome[ProtectedReplicaExport, Error].success(
                ProtectedReplicaExport.cursor_ahead(boundary.take())
            ),
        )
    var more = _HasMore(page.has_more())
    var batch = page^.take_batch()
    try:
        var storage = EffectConstruction[
            ReplicaTransferError[R.Protection.Error], R
        ](
            capture.construction.memory().try_clone(),
            ReplicaTransferError[R.Protection.Error].memory,
        )
        var program = capture.transfer.seal[R](
            storage, capture.session.try_clone(), batch.take()
        )
        var mapped = program^.map_error_with_storage[
            NoneType,
            Error,
            _transfer_error[R.Journal.Error, R.Protection.Error],
        ](capture.construction, None)
        return mapped^.map_with_storage[
            _HasMore, ProtectedReplicaExport, _payload
        ](capture.construction, more)
    except error:
        return .construction_refused(capture.construction, error^)


__extension ProtectedReplicaTransfer:
    def export[
        R: HasMemory & HasEventJournal & HasReplicaProtection
    ](
        self,
        construction: EffectConstruction[
            ProtectedReplicaExportError[R.Journal.Error, R.Protection.Error], R
        ],
        var session: ReplicaSessionId,
        var source: ReplicaId,
        var stream: JournalStream,
        after: JournalCursor,
        limit: ReplicaLimit,
    ) -> Effect[
        ProtectedReplicaExport,
        ProtectedReplicaExportError[R.Journal.Error, R.Protection.Error],
        R,
    ]:
        comptime Error = ProtectedReplicaExportError[
            R.Journal.Error, R.Protection.Error
        ]
        try:
            var next = _Export[R](
                self.try_clone(), session^, construction.try_clone()
            )
            var exported = EventReplicator.export_mapped[
                R, Error, _export_error[R.Journal.Error, R.Protection.Error]
            ](construction, source^, stream^, after, limit)
            return exported^.flat_map_with_storage[
                _Export[R], ProtectedReplicaExport, _page[R]
            ](construction, next^)
        except error:
            return .construction_refused(construction, error^)


from .replica_protection import open_program
from .event_log_remote import ReplicaImportPermit, ReplicaSync, ReplicaSyncError
from .replica_cursor import HasReplicaCursorStore
from ..schema.json import JsonParser
from ..schema.issue import SchemaIssueKind, IssueSegment


struct _PayloadInput(Movable, UnsafeAuditedCapture):
    var gate: BlockingSpinLock
    var payload: Optional[ProtectedReplicaPayload]

    def __init__(out self, var payload: ProtectedReplicaPayload):
        self.gate = BlockingSpinLock()
        self.payload = payload^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[ProtectedReplicaPayload]()


@fieldwise_init
struct _Open[P: Movable & Deinitable, R: HasMemory](
    Movable, UnsafeAuditedCapture
):
    var codec: BoxedPureCodec[ReplicaBatch, JsonValue]
    var policy: ParsePolicy
    var construction: EffectConstruction[ReplicaTransferError[Self.P], Self.R]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[ReplicaBatch]()
        require_owned_capture[
            EffectConstruction[ReplicaTransferError[Self.P], Self.R]
        ]()

    @staticmethod
    def claim(
        input: SharedSlot[_PayloadInput], mut env: Self.R
    ) -> Outcome[ProtectedReplicaPayload, ReplicaTransferError[Self.P]]:
        var pointer = input._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=pointer[].gate)):
            if pointer[].payload:
                return .success(pointer[].payload.take())
        return .failure(.input_consumed())

    @staticmethod
    def decode(
        capture: Self, bytes: EncodedBytes
    ) -> Outcome[ReplicaBatch, ReplicaTransferError[Self.P]]:
        # JSON syntax includes the UTF-8 diagnostic, before parser or codec access.
        try:
            _ = StringSpan(from_utf8=bytes.as_span())
        except error:
            try:
                var text = EncodingBytes(capture.construction.memory())
                text.write(error)
                text.check_write()
                var issue = SchemaIssue(SchemaIssueKind.invalid_json)
                issue.detail = IssueSegment.owned_field(
                    text.as_slice(), capture.construction.memory()
                )
                return .failure(.schema(issue^))
            except refused:
                return .failure(.memory(refused))
        var parser: JsonParser
        try:
            parser = JsonParser(capture.construction.memory())
        except error:
            return .failure(.memory(error))
        try:
            var encoded = parser.parse(bytes.as_span(), capture.policy)
            return .success(capture.codec.decode_ref(encoded))
        except issue:
            return .failure(.schema(issue^))


@fieldwise_init
struct _Opened[P: Movable & Deinitable, R: HasMemory](Movable):
    var capture: _Open[Self.P, Self.R]
    var bytes: EncodedBytes

    @staticmethod
    def run(
        input: Self, mut env: Self.R
    ) -> Outcome[ReplicaBatch, ReplicaTransferError[Self.P]]:
        return _Open[Self.P, Self.R].decode(input.capture, input.bytes)


def _decode_opened[
    P: Movable & Deinitable, R: HasMemory
](capture: _Open[P, R], var bytes: EncodedBytes, mut env: R) -> Effect[
    ReplicaBatch, ReplicaTransferError[P], R
]:
    try:
        var input = _Opened[P, R](
            _Open[P, R](
                capture.codec.try_clone(),
                capture.policy,
                capture.construction.try_clone(),
            ),
            bytes^,
        )
        return ._leaf_with_storage[_Opened[P, R], _Opened[P, R].run](
            capture.construction, input^
        )
    except error:
        return .construction_refused(capture.construction, error^)


def _open_payload[
    R: HasMemory & HasReplicaProtection
](
    capture: _Open[R.Protection.Error, R],
    var payload: ProtectedReplicaPayload,
    mut env: R,
) -> Effect[ReplicaBatch, ReplicaTransferError[R.Protection.Error], R]:
    comptime Error = ReplicaTransferError[R.Protection.Error]
    try:
        var next = _Open[R.Protection.Error, R](
            capture.codec.try_clone(),
            capture.policy,
            capture.construction.try_clone(),
        )
        var opened = open_program[R](payload^, capture.construction.memory())
        var mapped = opened^.map_error_with_storage[
            NoneType, Error, _protection[R.Protection.Error]
        ](capture.construction, None)
        return mapped^.flat_map_with_storage[
            _Open[R.Protection.Error, R],
            ReplicaBatch,
            _decode_opened[R.Protection.Error, R],
        ](capture.construction, next^)
    except error:
        return .construction_refused(capture.construction, error^)


__extension ProtectedReplicaTransfer:
    def open[
        R: HasMemory & HasReplicaProtection
    ](
        self,
        construction: EffectConstruction[
            ReplicaTransferError[R.Protection.Error], R
        ],
        expected: ReplicaSessionId,
        var payload: ProtectedReplicaPayload,
    ) -> Effect[ReplicaBatch, ReplicaTransferError[R.Protection.Error], R]:
        if payload.session != expected:
            return .from_result_once_with_storage(
                construction, .failure(.session_mismatch())
            )
        comptime Capture = _Open[R.Protection.Error, R]
        try:
            var owner = (
                construction.memory()
                .reserve[_PayloadInput]()
                .initialize(_PayloadInput(payload^))
                .share()
            )
            var next = Capture(
                self.codec.try_clone(), self.policy, construction.try_clone()
            )
            var claimed = Effect[
                ProtectedReplicaPayload,
                ReplicaTransferError[R.Protection.Error],
                R,
            ]._leaf_with_storage[SharedSlot[_PayloadInput], Capture.claim](
                construction, owner^
            )
            return claimed^.flat_map_with_storage[
                Capture, ReplicaBatch, _open_payload[R]
            ](construction, next^)
        except error:
            return .construction_refused(construction, error^)


@fieldwise_init
struct ProtectedReplicaImportError[
    P: Movable & Deinitable, J: Movable & Deinitable, C: Movable & Deinitable
](Movable, UnsafeAuditedCapture):
    var _arm: Variant[
        _Detail[ReplicaTransferError[Self.P], 0],
        _Detail[ReplicaSyncError[Self.J, Self.C], 1],
    ]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[ReplicaTransferError[Self.P]]()
        require_owned_capture[ReplicaSyncError[Self.J, Self.C]]()

    @staticmethod
    def transfer(var error: ReplicaTransferError[Self.P]) -> Self:
        return Self(_Detail[ReplicaTransferError[Self.P], 0](error^))

    @staticmethod
    def sync(var error: ReplicaSyncError[Self.J, Self.C]) -> Self:
        return Self(_Detail[ReplicaSyncError[Self.J, Self.C], 1](error^))

    @staticmethod
    def memory(error: MemoryError) -> Self:
        return .transfer(.memory(error))

    def is_transfer(self) -> Bool:
        return self._arm.isa[_Detail[ReplicaTransferError[Self.P], 0]]()

    def into_parts(
        deinit self,
    ) -> Variant[
        _Detail[ReplicaTransferError[Self.P], 0],
        _Detail[ReplicaSyncError[Self.J, Self.C], 1],
    ]:
        return self._arm^


def _import_transfer[
    P: Movable & Deinitable, J: Movable & Deinitable, C: Movable & Deinitable
](
    none: NoneType, var error: ReplicaTransferError[P]
) -> ProtectedReplicaImportError[P, J, C]:
    return .transfer(error^)


def _import_sync[
    P: Movable & Deinitable, J: Movable & Deinitable, C: Movable & Deinitable
](var error: ReplicaSyncError[J, C]) -> ProtectedReplicaImportError[P, J, C]:
    return .sync(error^)


def _authenticated_import[
    R: HasMemory
    & HasReplicaProtection
    & HasEventJournal
    & HasReplicaCursorStore
](
    construction: EffectConstruction[
        ProtectedReplicaImportError[
            R.Protection.Error, R.Journal.Error, R.Store.Error
        ],
        R,
    ],
    var batch: ReplicaBatch,
    mut env: R,
) -> Effect[
    ReplicaSync,
    ProtectedReplicaImportError[
        R.Protection.Error, R.Journal.Error, R.Store.Error
    ],
    R,
]:
    comptime Error = ProtectedReplicaImportError[
        R.Protection.Error, R.Journal.Error, R.Store.Error
    ]
    try:
        var permit = ReplicaImportPermit._authenticated(batch)
        return EventReplicator.import_and_ack_mapped[
            R,
            Error,
            _import_sync[R.Protection.Error, R.Journal.Error, R.Store.Error],
        ](construction, batch^, permit^)
    except error:
        return .construction_refused(construction, error^)


__extension ProtectedReplicaTransfer:
    def import_and_ack[
        R: HasMemory
        & HasReplicaProtection
        & HasEventJournal
        & HasReplicaCursorStore
    ](
        self,
        construction: EffectConstruction[
            ProtectedReplicaImportError[
                R.Protection.Error, R.Journal.Error, R.Store.Error
            ],
            R,
        ],
        expected: ReplicaSessionId,
        var payload: ProtectedReplicaPayload,
    ) -> Effect[
        ReplicaSync,
        ProtectedReplicaImportError[
            R.Protection.Error, R.Journal.Error, R.Store.Error
        ],
        R,
    ]:
        comptime Error = ProtectedReplicaImportError[
            R.Protection.Error, R.Journal.Error, R.Store.Error
        ]
        try:
            var source = EffectConstruction[
                ReplicaTransferError[R.Protection.Error], R
            ](
                construction.memory().try_clone(),
                ReplicaTransferError[R.Protection.Error].memory,
            )
            var opened = self.open[R](source, expected, payload^)
            var mapped = opened^.map_error_with_storage[
                NoneType,
                Error,
                _import_transfer[
                    R.Protection.Error, R.Journal.Error, R.Store.Error
                ],
            ](construction, None)
            return mapped^.flat_map_with_storage[
                EffectConstruction[Error, R],
                ReplicaSync,
                _authenticated_import[R],
            ](construction, construction.try_clone())
        except error:
            return .construction_refused(construction, error^)
