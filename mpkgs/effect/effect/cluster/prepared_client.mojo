"""Prepared unary submission borrows input and writes into store-owned payloads."""
from std.utils import Variant
from ..core.outcome import Outcome
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..core.encoded import EncodedBytes
from ..memory.storage import SharedSlot, MemoryError
from ..rpc.definition import RpcCallId
from ..rpc.wire import RpcEnvelopePolicy
from ..rpc.prepared.client import PreparedRpcPayloadCodec, PreparedRpcOperation
from ..rpc.prepared.wire import (
    PreparedRpcWire,
    PreparedRpcWireError,
    _Wire,
    _Payload,
    _Missing,
)
from ..schema.issue import SchemaIssue
from ..time.duration import UtcMillis
from .typed import ClusterAddress
from .identity import ClusterRequestId
from .types import AcceptancePolicy, ClusterError
from .client_types import ClusterClientError


@fieldwise_init
struct PreparedClusterSubmission[
    Q: Movable & Deinitable, origin: ImmOrigin, call_origin: ImmOrigin
](Movable):
    var address: ClusterAddress
    var request_id: ClusterRequestId
    var request: Pointer[Self.Q, Self.origin]
    var call: Pointer[RpcCallId, Self.call_origin]
    var idempotency_key: Optional[EncodedBytes]
    var accepted_at: UtcMillis
    var policy: AcceptancePolicy


@fieldwise_init
struct _Client(Movable):
    var error: ClusterClientError[ClusterError]

    def take(deinit self) -> ClusterClientError[ClusterError]:
        return self.error^


struct PreparedClusterClientError(Movable, UnsafeAuditedCapture):
    """Physical refusal remains separate from the original client/store cause.
    """

    var _arm: Variant[MemoryError, _Client]

    def __init__(out self, var arm: Variant[MemoryError, _Client]):
        self._arm = arm^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[ClusterClientError[ClusterError]]()

    @staticmethod
    def memory(error: MemoryError) -> Self:
        return Self(error.copy())

    @staticmethod
    def client(var error: ClusterClientError[ClusterError]) -> Self:
        return Self(_Client(error^))

    def is_memory(self) -> Bool:
        return self._arm.isa[MemoryError]()

    def is_client(self) -> Bool:
        return self._arm.isa[_Client]()

    def take_memory(deinit self) raises Self -> MemoryError:
        if not self.is_memory():
            raise self^
        return self._arm^.unwrap[MemoryError]()

    def take_client(
        deinit self,
    ) raises Self -> ClusterClientError[ClusterError]:
        if not self.is_client():
            raise self^
        var arm = self._arm^.unwrap[_Client]()
        return arm^.take()


def _schema(
    var issue: SchemaIssue, request: Bool
) -> PreparedClusterClientError:
    if issue.memory:
        return .memory(issue.memory.value())
    if request:
        return .client(ClusterClientError[ClusterError].request_schema(issue^))
    return .client(ClusterClientError[ClusterError].reply_schema(issue^))


def _wire(
    var error: PreparedRpcWireError, request: Bool
) -> PreparedClusterClientError:
    var arm = error^.into_parts()
    if arm.isa[MemoryError]():
        return .memory(arm^.unwrap[MemoryError]())
    if arm.isa[_Wire]():
        return .client(
            ClusterClientError[ClusterError].wire(arm^.unwrap[_Wire]().take())
        )
    if arm.isa[_Payload]():
        return _schema(arm^.unwrap[_Payload]().take(), request)
    if arm.isa[_Missing]():
        return .client(ClusterClientError[ClusterError].missing_frame())
    return .client(ClusterClientError[ClusterError].extra_frames())


@fieldwise_init
struct PreparedClusterClient[C: PreparedRpcPayloadCodec](
    Movable, UnsafeAuditedCapture
):
    var operation: SharedSlot[PreparedRpcOperation[Self.C]]
    var policy: RpcEnvelopePolicy
    var wire: PreparedRpcWire

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.C]()

    @staticmethod
    def new(
        var operation: SharedSlot[PreparedRpcOperation[Self.C]],
        policy: RpcEnvelopePolicy,
        var wire: PreparedRpcWire,
    ) -> Self:
        return Self(operation^, policy.copy(), wire^)

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.operation.try_clone(),
            self.policy.copy(),
            self.wire.try_clone(),
        )


from ..core.identity import _ErasedIdentity
from ..rpc.prepared.client import check_frame_storage
from ..rpc.prepared.wire import (
    PreparedRpcHeader,
    PreparedRpcMetadataEntry,
    PreparedRpcEncoder,
    PreparedRpcDecoder,
    PreparedRpcEnvelope,
)
from ..rpc.wire import RpcEnvelopeKind
from ..schema.owned_writer import JsonWriter
from .identity import ClusterObserverId
from .types import MessageAcceptance
from .client_types import ClusterPoll
from .memory_store.prepared import MemoryClusterMessageStore
from .memory_store.payload import (
    PreparedAcceptedRequest,
    PreparedClusterStoreError,
    PreparedClusterPayloadReservation,
    PreparedClusterObservation,
)


def _store(var error: PreparedClusterStoreError) -> PreparedClusterClientError:
    var arm = error^.into_parts()
    if arm.isa[MemoryError]():
        return .memory(arm^.unwrap[MemoryError]())
    return .client(
        ClusterClientError[ClusterError].store(arm^.unwrap[ClusterError]())
    )


@fieldwise_init
struct _WriteRequest[C: PreparedRpcPayloadCodec, co: ImmOrigin, qo: ImmOrigin](
    Movable, def(mut JsonWriter) raises SchemaIssue -> None
):
    var codec: Pointer[Self.C, Self.co]
    var request: Pointer[Self.C.Request, Self.qo]

    def __call__(self, mut writer: JsonWriter) raises SchemaIssue:
        self.codec[].write_request(self.request[], writer)


__extension PreparedClusterSubmission:
    def into_parts(
        deinit self,
    ) -> Tuple[
        ClusterAddress,
        ClusterRequestId,
        Pointer[Self.Q, Self.origin],
        Pointer[RpcCallId, Self.call_origin],
        Optional[EncodedBytes],
        UtcMillis,
        AcceptancePolicy,
    ]:
        return (
            self.address^,
            self.request_id^,
            self.request,
            self.call,
            self.idempotency_key^,
            self.accepted_at,
            self.policy,
        )


__extension PreparedClusterClient:
    def submit[
        records: Int,
        addresses: Int,
        chunks: Int,
        observers: Int,
        origin: ImmOrigin,
        call_origin: ImmOrigin,
    ](
        self,
        store: MemoryClusterMessageStore[
            _ErasedIdentity, records, addresses, chunks, observers
        ],
        var input: PreparedClusterSubmission[
            Self.C.Request, origin, call_origin
        ],
    ) raises PreparedClusterClientError -> MessageAcceptance:
        var payload: PreparedClusterPayloadReservation
        try:
            payload = store.reserve_prepared_payload()
            check_frame_storage(payload.capacity(), self.policy)
        except error:
            raise PreparedClusterClientError.memory(error)
        var encoder: PreparedRpcEncoder
        try:
            encoder = self.wire.reserve_encode(
                self.policy, self.operation.value().limits()
            )
        except error:
            raise PreparedClusterClientError.memory(error)
        var header = PreparedRpcHeader[origin_of(self, input.call[])](
            self.operation.value().spec().id.as_str(),
            self.operation.value().spec().version,
            input.call[].as_str(),
            RpcEnvelopeKind.request(),
            None,
        )
        var write = _WriteRequest(
            Pointer(to=self.operation.value().codec()), input.request
        )
        var metadata = Span[
            mut=False, PreparedRpcMetadataEntry, origin_of(self)
        ]()
        try:
            encoder^.encode(header, metadata, payload.buffer_mut(), write^)
        except error:
            raise _wire(error^, True)
        var address, request, _, _, key, accepted_at, policy = (
            input^.into_parts()
        )
        var accepted = PreparedAcceptedRequest[_ErasedIdentity](
            address^._erase(),
            _ErasedIdentity.from_stable[
                ClusterRequestId.RoleType, ClusterRequestId.RoleType.ROLE_TAG
            ](request^),
            key^,
            Int(accepted_at.value()),
            policy,
        )
        try:
            return store.accept_prepared_now(accepted, payload^)
        except error:
            raise _store(error^)

    def poll[
        records: Int, addresses: Int, chunks: Int, observers: Int
    ](
        self,
        store: MemoryClusterMessageStore[
            _ErasedIdentity, records, addresses, chunks, observers
        ],
        var address: ClusterAddress,
        var request: ClusterRequestId,
        var observer: ClusterObserverId,
        call: RpcCallId,
    ) raises PreparedClusterClientError -> ClusterPoll[
        Self.C.Success, Self.C.DomainError
    ]:
        var decoder: PreparedRpcDecoder
        try:
            decoder = self.wire.reserve_decode(
                self.policy, self.operation.value().limits()
            )
        except error:
            raise PreparedClusterClientError.memory(error)
        var observed: PreparedClusterObservation[chunks]
        try:
            observed = store.observe_prepared_now(
                address^._erase(),
                _ErasedIdentity.from_stable[
                    ClusterRequestId.RoleType,
                    ClusterRequestId.RoleType.ROLE_TAG,
                ](request^),
                _ErasedIdentity.from_stable[
                    ClusterObserverId.RoleType,
                    ClusterObserverId.RoleType.ROLE_TAG,
                ](observer^),
                None,
            )
        except error:
            raise _store(error^)
        if observed.count() != 0:
            raise PreparedClusterClientError.client(
                ClusterClientError[ClusterError].unexpected_chunks()
            )
        if not observed.reply():
            return .pending(observed.disposition())
        var possible_reply = observed^.into_reply()
        var reply = possible_reply.take()
        var envelope: PreparedRpcEnvelope
        try:
            envelope = decoder^.decode(reply.payload.as_span())
        except error:
            raise _wire(error^, False)
        if (
            envelope.header().operation
            != self.operation.value().spec().id.as_str()
            or envelope.header().version
            != self.operation.value().spec().version
        ):
            raise PreparedClusterClientError.client(
                ClusterClientError[ClusterError].operation_mismatch()
            )
        if envelope.header().call != call.as_str():
            raise PreparedClusterClientError.client(
                ClusterClientError[ClusterError].correlation_mismatch()
            )
        var kind = envelope.header().kind.copy()
        try:
            envelope.check_payload()
        except issue:
            raise _schema(issue^, False)
        try:
            if reply.kind == 0 and kind.is_success():
                return .completed(
                    Outcome[Self.C.Success, Self.C.DomainError].success(
                        self.operation.value()
                        .codec()
                        .read_success(envelope.payload())
                    )
                )
            if reply.kind == 1 and kind.is_domain_error():
                return .completed(
                    Outcome[Self.C.Success, Self.C.DomainError].failure(
                        self.operation.value()
                        .codec()
                        .read_error(envelope.payload())
                    )
                )
        except issue:
            raise _schema(issue^, False)
        raise PreparedClusterClientError.client(
            ClusterClientError[ClusterError].kind_mismatch()
        )
