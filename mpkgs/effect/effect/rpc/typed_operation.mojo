"""Typed operation codecs retain the selected schema and allocation authority."""
from .definition import (
    OperationId,
    RpcVersion,
    RpcOperationKind,
    RpcOperationSpec,
)
from ..schema.codec_parts.boxed import BoxedPureCodec
from ..schema.json import JsonValue
from ..schema.context import ParseLimits
from ..schema.issue import SchemaIssue
from ..core.encoded import EncodedBytes
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..memory.storage import PreparedMemory, MemoryError, SharedErasedLease


@fieldwise_init
struct _Key[Q: Movable & Deinitable](Movable):
    var owner: SharedErasedLease
    var invoke: def(
        Pointer[UInt8, MutUnsafeUntrackedOrigin], Self.Q
    ) thin raises SchemaIssue -> EncodedBytes

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.owner.try_clone(), self.invoke)


@fieldwise_init
struct RpcOperation[
    Q: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](Movable, UnsafeAuditedCapture):
    var _spec: RpcOperationSpec
    var _request: BoxedPureCodec[Self.Q, JsonValue]
    var _success: BoxedPureCodec[Self.A, JsonValue]
    var _error: BoxedPureCodec[Self.E, JsonValue]
    var _limits: ParseLimits
    var _key: Optional[_Key[Self.Q]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Q]()
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()

    @staticmethod
    def unary(
        var id: OperationId,
        version: RpcVersion,
        var request: BoxedPureCodec[Self.Q, JsonValue],
        var success: BoxedPureCodec[Self.A, JsonValue],
        var error: BoxedPureCodec[Self.E, JsonValue],
        limits: ParseLimits,
        controls: PreparedMemory,
    ) raises MemoryError -> Self:
        return Self(
            RpcOperationSpec(id^, version, RpcOperationKind.Unary),
            request^,
            success^,
            error^,
            limits,
            None,
        )

    def spec(ref self) -> ref[self] RpcOperationSpec:
        return self._spec

    def request_codec(ref self) -> ref[self] BoxedPureCodec[Self.Q, JsonValue]:
        return self._request

    def success_codec(ref self) -> ref[self] BoxedPureCodec[Self.A, JsonValue]:
        return self._success

    def error_codec(ref self) -> ref[self] BoxedPureCodec[Self.E, JsonValue]:
        return self._error

    def limits(self) -> ParseLimits:
        return self._limits

    def try_clone(self) raises MemoryError -> Self:
        var key: Optional[_Key[Self.Q]] = None
        if self._key:
            key = self._key.value().try_clone()
        return Self(
            self._spec.try_clone(),
            self._request.try_clone(),
            self._success.try_clone(),
            self._error.try_clone(),
            self._limits,
            key^,
        )

    def with_idempotency_key[
        F: def(Self.Q) raises SchemaIssue -> EncodedBytes
    ](
        deinit self, var callback: F, controls: PreparedMemory
    ) raises MemoryError -> Self:
        require_owned_capture[F]()
        self._key = _Key[Self.Q](
            controls.reserve[F]().initialize(callback^).erase().share(),
            Self._invoke_key[F],
        )
        return self^

    @staticmethod
    def _invoke_key[
        F: def(Self.Q) raises SchemaIssue -> EncodedBytes
    ](
        owner: Pointer[UInt8, MutUnsafeUntrackedOrigin], request: Self.Q
    ) raises SchemaIssue -> EncodedBytes:
        return owner.unsafe_bitcast[F]()[](request)

    def idempotency_key(
        self, request: Self.Q
    ) raises SchemaIssue -> Optional[EncodedBytes]:
        if not self._key:
            return None
        ref key = self._key.value()
        return key.invoke(key.owner._unsafe_data(), request)

    def with_error_codec[
        Next: Movable & Deinitable
    ](
        self, var error: BoxedPureCodec[Next, JsonValue]
    ) raises MemoryError -> RpcOperation[Self.Q, Self.A, Next]:
        var key: Optional[_Key[Self.Q]] = None
        if self._key:
            key = self._key.value().try_clone()
        return RpcOperation[Self.Q, Self.A, Next](
            self._spec.try_clone(),
            self._request.try_clone(),
            self._success.try_clone(),
            error^,
            self._limits,
            key^,
        )
