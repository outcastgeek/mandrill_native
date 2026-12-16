"""Address-bound unary RPC client over the existing authoritative cluster store."""
from std.atomic import Atomic
from std.builtin.rebind import rebind, rebind_var
from .typed import ClusterAddress
from .identity import ClusterRequestId, ClusterObserverId
from .types import (
    HasClusterMessageStore,
    MessageAcceptance,
    StoreMutation,
    AcceptedRequest,
    AcceptancePolicy,
    ClusterAddress as RawAddress,
)
from .client_types import ClusterClientError, ClusterPoll
from ..rpc.typed_operation import RpcOperation
from ..rpc.definition import RpcCallId
from ..rpc.wire import (
    RpcEnvelopePolicy,
    RpcWireError,
    encode_request,
    decode_envelope,
)
from ..encoding.frame import complete_frames
from ..schema.validation import check_json_limits
from ..schema.context import (
    ParsePolicy,
    SchemaErrorMode,
    UnknownFields,
    DuplicateFields,
)
from ..core.computation import Effect, EffectConstruction, Exit, _capacity_exit
from ..core.outcome import Outcome, FailureReason
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..core.encoded import EncodedBytes
from ..core.identity import _ErasedIdentity
from ..memory.storage import HasMemory, PreparedMemory, MemoryError, SharedSlot
from ..time.duration import UtcMillis


def _check[
    Backend: Movable & Deinitable, R: HasMemory & HasClusterMessageStore
]():
    comptime assert (
        R.Store.Error == Backend
    ), "cluster client preserves the exact store error"
    comptime assert (
        R.Store.Key == _ErasedIdentity
    ), "typed cluster client requires canonical identities"
    comptime assert (
        R.Store.Bytes == EncodedBytes
    ), "typed cluster client requires canonical saved frame bytes"


struct _Once[C: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    var claimed: Atomic[Int64]
    var value: Optional[Self.C]

    def __init__(out self, var value: Self.C):
        self.claimed = Atomic(Int64(0))
        self.value = value^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.C]()


@fieldwise_init
struct ClusterClient[
    Q: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    Backend: Movable & Deinitable,
](Movable, UnsafeAuditedCapture):
    comptime Error = ClusterClientError[Self.Backend]
    var operation: RpcOperation[Self.Q, Self.A, Self.E]
    var policy: RpcEnvelopePolicy

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[RpcOperation[Self.Q, Self.A, Self.E]]()

    @staticmethod
    def new(
        var operation: RpcOperation[Self.Q, Self.A, Self.E],
        var policy: RpcEnvelopePolicy,
    ) -> Self:
        return Self(operation^, policy^)

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.operation.try_clone(), self.policy.copy())

    def share(
        deinit self, controls: PreparedMemory
    ) raises MemoryError -> SharedSlot[Self]:
        return controls.reserve[Self]().initialize(self^).share()

    @staticmethod
    def _submit[
        R: HasMemory & HasClusterMessageStore
    ](
        capture: SharedSlot[
            _Once[_Submit[Self.Q, Self.A, Self.E, Self.Backend, R]]
        ],
        mut env: R,
    ) -> Exit[MessageAcceptance, Self.Error] where (
        R.Store.Error == Self.Backend
    ):
        _check[Self.Backend, R]()
        var pointer = capture._unsafe_mut_pointer()
        var expected = Int64(0)
        if (
            not pointer[].claimed.compare_exchange(expected, 1)
            or not pointer[].value
        ):
            return .failure(
                FailureReason[Self.Error].expected(Self.Error.input_consumed())
            )
        var data = pointer[].value.take()
        var client, address, request, value, call, accepted_at, acceptance, construction = (
            data^.into_parts()
        )
        var key: Optional[EncodedBytes]
        var payload: type_of(client.operation.request_codec().encode_ref(value))
        try:
            key = client.operation.idempotency_key(value)
            payload = client.operation.request_codec().encode_ref(value)
            check_json_limits(
                payload,
                ParsePolicy(
                    client.operation.limits(),
                    SchemaErrorMode.first(),
                    UnknownFields.reject(),
                    DuplicateFields.reject(),
                ),
            )
        except issue:
            return .failure(
                FailureReason[Self.Error].expected(
                    Self.Error.request_schema(issue^)
                )
            )
        var bytes: EncodedBytes
        try:
            bytes = encode_request(
                client.operation.spec(),
                call,
                payload,
                client.policy,
                construction.memory(),
            )
        except error:
            return .failure(
                FailureReason[Self.Error].expected(Self.Error.wire(error^))
            )
        _ = value^
        var identity: _ErasedIdentity
        try:
            identity = _ErasedIdentity.from_stable[
                ClusterRequestId.RoleType, ClusterRequestId.RoleType.ROLE_TAG
            ](request.try_clone())
        except error:
            return _capacity_exit[MessageAcceptance, Self.Error](
                construction._on_memory, error
            )
        var message = AcceptedRequest[_ErasedIdentity, EncodedBytes](
            address^._erase(),
            identity^,
            bytes^,
            key^,
            Int(accepted_at.value()),
            acceptance,
        )
        try:
            return .success(
                env.cluster_message_store().accept_now(
                    rebind[AcceptedRequest[R.Store.Key, R.Store.Bytes]](message)
                )
            )
        except error:
            return .failure(
                FailureReason[Self.Error].expected(
                    Self.Error.uncertain_for[R.Store](request^, error^)
                )
            )

    def submit[
        R: HasMemory & HasClusterMessageStore
    ](
        self,
        construction: EffectConstruction[Self.Error, R],
        var address: ClusterAddress,
        var request: ClusterRequestId,
        var value: Self.Q,
        var call: RpcCallId,
        accepted_at: UtcMillis,
        acceptance: AcceptancePolicy,
    ) -> Effect[MessageAcceptance, Self.Error, R] where (
        R.Store.Error == Self.Backend
    ):
        _check[Self.Backend, R]()
        comptime Data = _Submit[Self.Q, Self.A, Self.E, Self.Backend, R]
        var owner: SharedSlot[_Once[Data]]
        try:
            var selected = construction.try_clone()
            var data = Data(
                self.try_clone(),
                address^,
                request^,
                value^,
                call^,
                accepted_at,
                acceptance,
                selected^,
            )
            owner = (
                construction.memory()
                .reserve[_Once[Data]]()
                .initialize(_Once[Data](data^))
                .share()
            )
        except error:
            return .refused(error^, construction._on_memory)
        return Effect[
            MessageAcceptance, Self.Error, R
        ].leaf_reason_with_storage[SharedSlot[_Once[Data]], Self._submit[R]](
            construction, owner^
        )

    @staticmethod
    def _poll[
        R: HasMemory & HasClusterMessageStore
    ](
        capture: _Poll[Self.Q, Self.A, Self.E, Self.Backend, R], mut env: R
    ) -> Exit[ClusterPoll[Self.A, Self.E], Self.Error] where (
        R.Store.Error == Self.Backend
    ):
        _check[Self.Backend, R]()
        var observed: type_of(
            env.cluster_message_store().observe_now(
                rebind[RawAddress[R.Store.Key]](capture.address),
                rebind[R.Store.Key](capture.request),
                rebind[R.Store.Key](capture.observer),
                None,
            )
        )
        try:
            observed = env.cluster_message_store().observe_now(
                rebind[RawAddress[R.Store.Key]](capture.address),
                rebind[R.Store.Key](capture.request),
                rebind[R.Store.Key](capture.observer),
                None,
            )
        except error:
            return .failure(
                FailureReason[Self.Error].expected(
                    Self.Error.store_for[R.Store](error^)
                )
            )
        if observed.count != 0:
            return .failure(
                FailureReason[Self.Error].expected(
                    Self.Error.unexpected_chunks()
                )
            )
        if not observed.reply:
            return .success(
                ClusterPoll[Self.A, Self.E].pending(observed.disposition)
            )
        ref reply = observed.reply.value()
        var frames: type_of(
            complete_frames(
                rebind[EncodedBytes](reply.payload).as_span(),
                capture.client.policy.frame,
            )
        )
        try:
            frames = complete_frames(
                rebind[EncodedBytes](reply.payload).as_span(),
                capture.client.policy.frame,
            )
        except error:
            return .failure(
                FailureReason[Self.Error].expected(
                    Self.Error.wire(RpcWireError.frame(error^))
                )
            )
        if frames.count == 0:
            return .failure(
                FailureReason[Self.Error].expected(Self.Error.missing_frame())
            )
        if frames.count > 1:
            return .failure(
                FailureReason[Self.Error].expected(Self.Error.extra_frames())
            )
        var envelope: type_of(
            decode_envelope(
                frames.payload,
                capture.client.policy,
                capture.construction.memory(),
            )
        )
        try:
            envelope = decode_envelope(
                frames.payload,
                capture.client.policy,
                capture.construction.memory(),
            )
        except error:
            return .failure(
                FailureReason[Self.Error].expected(Self.Error.wire(error^))
            )
        if (
            envelope.operation != capture.client.operation.spec().id
            or envelope.version != capture.client.operation.spec().version
        ):
            return .failure(
                FailureReason[Self.Error].expected(
                    Self.Error.operation_mismatch()
                )
            )
        if envelope.call != capture.call:
            return .failure(
                FailureReason[Self.Error].expected(
                    Self.Error.correlation_mismatch()
                )
            )
        try:
            check_json_limits(
                envelope.payload,
                ParsePolicy(
                    capture.client.operation.limits(),
                    SchemaErrorMode.first(),
                    UnknownFields.reject(),
                    DuplicateFields.reject(),
                ),
            )
        except issue:
            return .failure(
                FailureReason[Self.Error].expected(
                    Self.Error.reply_schema(issue^)
                )
            )
        if reply.kind == 0 and envelope.kind.is_success():
            try:
                return .success(
                    ClusterPoll[Self.A, Self.E].completed(
                        Outcome[Self.A, Self.E].success(
                            capture.client.operation.success_codec().decode_ref(
                                envelope.payload
                            )
                        )
                    )
                )
            except issue:
                return .failure(
                    FailureReason[Self.Error].expected(
                        Self.Error.reply_schema(issue^)
                    )
                )
        if reply.kind == 1 and envelope.kind.is_domain_error():
            try:
                return .success(
                    ClusterPoll[Self.A, Self.E].completed(
                        Outcome[Self.A, Self.E].failure(
                            capture.client.operation.error_codec().decode_ref(
                                envelope.payload
                            )
                        )
                    )
                )
            except issue:
                return .failure(
                    FailureReason[Self.Error].expected(
                        Self.Error.reply_schema(issue^)
                    )
                )
        return .failure(
            FailureReason[Self.Error].expected(Self.Error.kind_mismatch())
        )

    def poll[
        R: HasMemory & HasClusterMessageStore
    ](
        self,
        construction: EffectConstruction[Self.Error, R],
        var address: ClusterAddress,
        var request: ClusterRequestId,
        var observer: ClusterObserverId,
        var call: RpcCallId,
    ) -> Effect[ClusterPoll[Self.A, Self.E], Self.Error, R] where (
        R.Store.Error == Self.Backend
    ):
        _check[Self.Backend, R]()
        comptime Data = _Poll[Self.Q, Self.A, Self.E, Self.Backend, R]
        try:
            var data = Data(
                self.try_clone(),
                address^._erase(),
                _ErasedIdentity.from_stable[
                    ClusterRequestId.RoleType,
                    ClusterRequestId.RoleType.ROLE_TAG,
                ](request^),
                _ErasedIdentity.from_stable[
                    ClusterObserverId.RoleType,
                    ClusterObserverId.RoleType.ROLE_TAG,
                ](observer^),
                call^,
                construction.try_clone(),
            )
            return Effect[
                ClusterPoll[Self.A, Self.E], Self.Error, R
            ].leaf_reason_with_storage[Data, Self._poll[R]](construction, data^)
        except error:
            return .refused(error^, construction._on_memory)

    @staticmethod
    def _acknowledge[
        R: HasMemory & HasClusterMessageStore
    ](capture: _Acknowledge, mut env: R) -> Exit[
        StoreMutation, Self.Error
    ] where (R.Store.Error == Self.Backend):
        _check[Self.Backend, R]()
        try:
            return .success(
                env.cluster_message_store().acknowledge_reply_now(
                    rebind[RawAddress[R.Store.Key]](capture.address),
                    rebind[R.Store.Key](capture.request),
                    rebind[R.Store.Key](capture.observer),
                )
            )
        except error:
            return .failure(
                FailureReason[Self.Error].expected(
                    Self.Error.store_for[R.Store](error^)
                )
            )

    def acknowledge_reply[
        R: HasMemory & HasClusterMessageStore
    ](
        self,
        construction: EffectConstruction[Self.Error, R],
        var address: ClusterAddress,
        var request: ClusterRequestId,
        var observer: ClusterObserverId,
    ) -> Effect[StoreMutation, Self.Error, R] where (
        R.Store.Error == Self.Backend
    ):
        _check[Self.Backend, R]()
        return Effect[StoreMutation, Self.Error, R].leaf_reason_with_storage[
            _Acknowledge, Self._acknowledge[R]
        ](
            construction,
            _Acknowledge(
                address^._erase(),
                _ErasedIdentity.from_stable[
                    ClusterRequestId.RoleType,
                    ClusterRequestId.RoleType.ROLE_TAG,
                ](request^),
                _ErasedIdentity.from_stable[
                    ClusterObserverId.RoleType,
                    ClusterObserverId.RoleType.ROLE_TAG,
                ](observer^),
            ),
        )


@fieldwise_init
struct _Submit[
    Q: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    Backend: Movable & Deinitable,
    R: HasMemory,
](Movable, UnsafeAuditedCapture):
    comptime Client = ClusterClient[Self.Q, Self.A, Self.E, Self.Backend]
    comptime Construction = EffectConstruction[
        ClusterClientError[Self.Backend], Self.R
    ]
    var client: Self.Client
    var address: ClusterAddress
    var request: ClusterRequestId
    var value: Self.Q
    var call: RpcCallId
    var accepted_at: UtcMillis
    var acceptance: AcceptancePolicy
    var construction: Self.Construction

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Q]()
        require_owned_capture[Self.Client]()

    def into_parts(
        deinit self,
    ) -> Tuple[
        Self.Client,
        ClusterAddress,
        ClusterRequestId,
        Self.Q,
        RpcCallId,
        UtcMillis,
        AcceptancePolicy,
        Self.Construction,
    ]:
        return (
            self.client^,
            self.address^,
            self.request^,
            self.value^,
            self.call^,
            self.accepted_at,
            self.acceptance,
            self.construction^,
        )


@fieldwise_init
struct _Poll[
    Q: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    Backend: Movable & Deinitable,
    R: HasMemory,
](Movable, UnsafeAuditedCapture):
    var client: ClusterClient[Self.Q, Self.A, Self.E, Self.Backend]
    var address: RawAddress[_ErasedIdentity]
    var request: _ErasedIdentity
    var observer: _ErasedIdentity
    var call: RpcCallId
    var construction: EffectConstruction[
        ClusterClientError[Self.Backend], Self.R
    ]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[
            ClusterClient[Self.Q, Self.A, Self.E, Self.Backend]
        ]()


@fieldwise_init
struct _Acknowledge(Movable, UnsafeAuditedCapture):
    var address: RawAddress[_ErasedIdentity]
    var request: _ErasedIdentity
    var observer: _ErasedIdentity

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[_ErasedIdentity]()


@fieldwise_init
struct EntityProxy[
    Q: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    Backend: Movable & Deinitable,
](Movable, UnsafeAuditedCapture):
    comptime Client = ClusterClient[Self.Q, Self.A, Self.E, Self.Backend]
    comptime Error = ClusterClientError[Self.Backend]
    var _address: ClusterAddress
    var _client: SharedSlot[Self.Client]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Client]()

    @staticmethod
    def new(
        var address: ClusterAddress, var client: SharedSlot[Self.Client]
    ) -> Self:
        return Self(address^, client^)

    @staticmethod
    def from_client(
        var address: ClusterAddress,
        var client: Self.Client,
        controls: PreparedMemory,
    ) raises MemoryError -> Self:
        return Self.new(address^, client^.share(controls))

    def address(ref self) -> ref[self] ClusterAddress:
        return self._address

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._address.try_clone(), self._client.try_clone())

    def submit[
        R: HasMemory & HasClusterMessageStore
    ](
        self,
        construction: EffectConstruction[Self.Error, R],
        var request: ClusterRequestId,
        var value: Self.Q,
        var call: RpcCallId,
        accepted_at: UtcMillis,
        acceptance: AcceptancePolicy,
    ) -> Effect[MessageAcceptance, Self.Error, R] where (
        R.Store.Error == Self.Backend
    ):
        var address: ClusterAddress
        try:
            address = self._address.try_clone()
        except error:
            return .refused(error^, construction._on_memory)
        return self._client.value().submit[R](
            construction,
            address^,
            request^,
            value^,
            call^,
            accepted_at,
            acceptance,
        )

    def poll[
        R: HasMemory & HasClusterMessageStore
    ](
        self,
        construction: EffectConstruction[Self.Error, R],
        var request: ClusterRequestId,
        var observer: ClusterObserverId,
        var call: RpcCallId,
    ) -> Effect[ClusterPoll[Self.A, Self.E], Self.Error, R] where (
        R.Store.Error == Self.Backend
    ):
        var address: ClusterAddress
        try:
            address = self._address.try_clone()
        except error:
            return .refused(error^, construction._on_memory)
        return self._client.value().poll[R](
            construction, address^, request^, observer^, call^
        )

    def acknowledge_reply[
        R: HasMemory & HasClusterMessageStore
    ](
        self,
        construction: EffectConstruction[Self.Error, R],
        var request: ClusterRequestId,
        var observer: ClusterObserverId,
    ) -> Effect[StoreMutation, Self.Error, R] where (
        R.Store.Error == Self.Backend
    ):
        var address: ClusterAddress
        try:
            address = self._address.try_clone()
        except error:
            return .refused(error^, construction._on_memory)
        return self._client.value().acknowledge_reply[R](
            construction, address^, request^, observer^
        )
