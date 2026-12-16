"""RFC 9110 file range delivery delegating directly to `effect_server::Reply::file_path`."""

from std.ffi import c_size_t
from effect import (
    Defect,
    Effect,
    EffectConstruction,
    FailureReason,
    LibraryDefect,
    MemoryError,
    Outcome,
    PendingOperation,
    RunContext,
)
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from .capabilities import HasAsgiRequest
from .errors import AsgiError
from .ffi import (
    ASGI_OK,
    ASGI_PENDING,
    CAsgiFileRangeSpec,
    CAsgiSlice,
    CAsgiValidators,
    ffi_bridge_send_file_range,
)
from .operations import HeaderBuf, _status_to_failure
from .validators import ResourceValidators


@fieldwise_init
struct FileRangeRequest[MaxHeaders: Int = 8](
    Copyable, Movable, UnsafeAuditedCapture
):
    """File delivery descriptor supporting RFC 9110 `Range`, `If-Range`, `206`, `416`, `HEAD`, and validators.
    """

    var path: String
    var content_type: String
    var headers: HeaderBuf[Self.MaxHeaders]
    var has_validators: Bool
    var validators: ResourceValidators

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    @staticmethod
    def create(
        path: StaticString,
        content_type: StaticString,
        headers: HeaderBuf[Self.MaxHeaders] = HeaderBuf[Self.MaxHeaders](),
    ) -> Self:
        return Self(
            String(path),
            String(content_type),
            headers.copy(),
            False,
            ResourceValidators.missing(),
        )

    @staticmethod
    def from_strings(
        path: String,
        content_type: String,
        headers: HeaderBuf[Self.MaxHeaders] = HeaderBuf[Self.MaxHeaders](),
    ) -> Self:
        return Self(
            path,
            content_type,
            headers.copy(),
            False,
            ResourceValidators.missing(),
        )

    def with_validators(self, validators: ResourceValidators) -> Self:
        var next = self.copy()
        next.has_validators = True
        next.validators = validators.copy()
        return next^


struct _SendFileRangeOp[Err: Movable & Deinitable, MaxHeaders: Int](
    PendingOperation, UnsafeAuditedCapture
):
    comptime A = NoneType
    comptime E = FailureReason[Self.Err]

    var invocation: c_size_t
    var req: FileRangeRequest[Self.MaxHeaders]
    var native_error: def(AsgiError) thin -> Self.Err

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Err]()

    def __init__(
        out self,
        invocation: c_size_t,
        var req: FileRangeRequest[Self.MaxHeaders],
        native_error: def(AsgiError) thin -> Self.Err,
    ):
        self.invocation = invocation
        self.req = req^
        self.native_error = native_error

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[NoneType, FailureReason[Self.Err]]]:
        if context.interrupted():
            return Outcome[NoneType, FailureReason[Self.Err]].failure(
                FailureReason[Self.Err].interrupted()
            )
        var raw_val = self.req.validators.to_c()
        var val_ptr = c_size_t(
            Int(Pointer(to=raw_val))
        ) if self.req.has_validators else c_size_t(0)
        var spec = CAsgiFileRangeSpec(
            CAsgiSlice.from_span(self.req.path.as_bytes()),
            CAsgiSlice.from_span(self.req.content_type.as_bytes()),
            self.req.headers._ptr(),
            c_size_t(self.req.headers.count),
            val_ptr,
        )
        var st = ffi_bridge_send_file_range(self.invocation, spec)
        _ = raw_val
        if st == ASGI_PENDING:
            return None
        if st != ASGI_OK:
            return Outcome[NoneType, FailureReason[Self.Err]].failure(
                _status_to_failure(st, self.native_error)
            )
        return Outcome[NoneType, FailureReason[Self.Err]].success(None)

    def cancelled(self) -> FailureReason[Self.Err]:
        return FailureReason[Self.Err].interrupted()

    def driver_lost(self) -> FailureReason[Self.Err]:
        return FailureReason[Self.Err].defected(
            Defect.library(LibraryDefect.RunDriverDropped)
        )


@fieldwise_init
struct _FileRangeCapture[Err: Movable & Deinitable, MaxHeaders: Int](
    Copyable, Movable, UnsafeAuditedCapture
):
    var req: FileRangeRequest[Self.MaxHeaders]
    var native_error: def(AsgiError) thin -> Self.Err

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Err]()


def _make_file_range_op[
    Err: Movable & Deinitable,
    R: HasAsgiRequest & Deinitable,
    MaxHeaders: Int,
](
    cap: _FileRangeCapture[Err, MaxHeaders], mut env: R, ctx: RunContext
) raises MemoryError -> _SendFileRangeOp[Err, MaxHeaders]:
    var inv = c_size_t(0)
    if case .some(conn) = env.asgi_connection():
        inv = conn.invocation_handle()
    return _SendFileRangeOp[Err, MaxHeaders](
        inv, cap.req.copy(), cap.native_error
    )


def asgi_send_file_range[
    Err: Movable & Deinitable,
    R: HasAsgiRequest & Deinitable,
    MaxHeaders: Int = 8,
](
    construction: EffectConstruction[Err, R],
    native_error: def(AsgiError) thin -> Err,
    req: FileRangeRequest[MaxHeaders],
) -> Effect[NoneType, Err, R]:
    """Commit a file-range response backed by untouched `effect_server::Reply::file_path`.
    """
    return Effect[NoneType, Err, R].pending_reason_with_storage[
        _FileRangeCapture[Err, MaxHeaders],
        _SendFileRangeOp[Err, MaxHeaders],
        _make_file_range_op[Err, R, MaxHeaders],
    ](
        construction,
        _FileRangeCapture[Err, MaxHeaders](req.copy(), native_error),
    )
