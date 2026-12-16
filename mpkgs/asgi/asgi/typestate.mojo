"""Linear/affine comptime ASGI 3.0 protocol typestate handles ("Pit of Success").

Every handle is move-only (non-Copyable) and phase-parameterized. Invalid protocol
sequences cannot compile:
  - Double `http.response.start`
  - Sending `http.response.body` before `http.response.start` or after `finish_body()`
  - Sending body bytes on bodyless statuses (`1xx`, `204`, `205`, `304`)
  - Sending `http.response.trailers` when `trailers=False` or before `finish_body()`
  - Sending WebSocket frames before `accept()` or after `close()`/`deny()`
  - Sending `lifespan.shutdown.complete` before `lifespan.startup.complete`
"""

from std.ffi import c_size_t
from effect import (
    Effect,
    EffectConstruction,
    MemoryError,
    Outcome,
    PendingOperation,
    RunContext,
)
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from .bytes import AsgiBytes
from .capabilities import HasAsgiRequest
from .errors import AsgiError
from .ffi import (
    ASGI_LIFESPAN_SHUTDOWN_COMPLETE,
    ASGI_LIFESPAN_SHUTDOWN_FAILED,
    ASGI_LIFESPAN_STARTUP_COMPLETE,
    ASGI_LIFESPAN_STARTUP_FAILED,
    CAsgiSlice,
)
from .operations import (
    HeaderBuf,
    _HttpBodyCapture,
    _HttpCompleteCapture,
    _HttpStartCapture,
    _HttpTrailersCapture,
    _LifespanCapture,
    _SendHttpBodyOp,
    _SendHttpCompleteOp,
    _SendHttpStartOp,
    _SendHttpTrailersOp,
    _SendLifespanOp,
    _SendWsAcceptOp,
    _SendWsCloseOp,
    _SendWsFrameOp,
    _WsAcceptCapture,
    _WsCloseCapture,
    _WsFrameCapture,
    _make_http_body_op,
    _make_http_complete_op,
    _make_http_start_op,
    _make_http_trailers_op,
    _make_lifespan_op,
    _make_ws_accept_op,
    _make_ws_close_op,
    _make_ws_frame_op,
)
from .file_range import (
    FileRangeRequest,
    _FileRangeCapture,
    _SendFileRangeOp,
    _make_file_range_op,
)
from .sse import (
    SsePolicy,
    SseRecord,
    _HttpSseCapture,
    _SendHttpSseOp,
    _make_http_sse_op,
)
from .static_http import (
    BodyStatus,
    HttpStatus,
    _is_bodyless_status,
)
from .types import AsgiConnection

# HTTP response phases
comptime HTTP_UNSTARTED = 0
comptime HTTP_STREAMING = 1
comptime HTTP_AWAIT_TRAILERS = 2
comptime HTTP_DONE = 3

# WebSocket session phases
comptime WS_CONNECTING = 0
comptime WS_OPEN = 1
comptime WS_CLOSED = 2

# Lifespan phases
comptime LIFESPAN_STARTING = 0
comptime LIFESPAN_RUNNING = 1
comptime LIFESPAN_DONE = 2


struct _HandlePendingOp[
    Inner: PendingOperation & UnsafeAuditedCapture,
    Out: Movable & Deinitable & UnsafeAuditedCapture,
    mint: def(c_size_t) thin -> Out,
](PendingOperation, UnsafeAuditedCapture):
    """Fused handle-returning PendingOperation eliminating extra `.map_with_storage` nodes.
    """

    comptime A = Self.Out
    comptime E = Self.Inner.E

    var inner: Self.Inner
    var handle_inv: c_size_t

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Inner]()
        require_owned_capture[Self.Out]()

    def __init__(out self, var inner: Self.Inner, handle_inv: c_size_t):
        self.inner = inner^
        self.handle_inv = handle_inv

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        var res = self.inner.poll(context)
        if not res:
            return None
        var outcome = res.take()
        try:
            _ = outcome^.take()
            return Outcome[Self.A, Self.E].success(Self.mint(self.handle_inv))
        except err:
            return Outcome[Self.A, Self.E].failure(err^)

    def cancelled(self) -> Self.E:
        return self.inner.cancelled()

    def request_interrupt(mut self):
        self.inner.request_interrupt()

    def driver_lost(self) -> Self.E:
        return self.inner.driver_lost()


struct _HandleOpCapture[
    InnerCap: Movable & Deinitable & UnsafeAuditedCapture,
](Movable, UnsafeAuditedCapture):
    var inner: Self.InnerCap
    var handle_inv: c_size_t

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.InnerCap]()

    def __init__(out self, var inner: Self.InnerCap, handle_inv: c_size_t):
        self.inner = inner^
        self.handle_inv = handle_inv

    def into_parts(deinit self) -> Tuple[Self.InnerCap, c_size_t]:
        return (self.inner^, self.handle_inv)


def _make_handle_op[
    InnerCap: Movable & Deinitable & UnsafeAuditedCapture,
    InnerOp: PendingOperation & UnsafeAuditedCapture,
    R: HasAsgiRequest & Deinitable,
    inner_factory: def(
        InnerCap, mut R, RunContext
    ) thin raises MemoryError -> InnerOp,
    Out: Movable & Deinitable & UnsafeAuditedCapture,
    mint: def(c_size_t) thin -> Out,
](
    cap: _HandleOpCapture[InnerCap], mut env: R, ctx: RunContext
) raises MemoryError -> _HandlePendingOp[InnerOp, Out, mint]:
    var op = inner_factory(cap.inner, env, ctx)
    return _HandlePendingOp[InnerOp, Out, mint](op^, cap.handle_inv)


def _make_handle_op_once[
    InnerCap: Movable & Deinitable & UnsafeAuditedCapture,
    InnerOp: PendingOperation & UnsafeAuditedCapture,
    R: HasAsgiRequest & Deinitable,
    inner_factory: def(
        var InnerCap, mut R, RunContext
    ) thin raises MemoryError -> InnerOp,
    Out: Movable & Deinitable & UnsafeAuditedCapture,
    mint: def(c_size_t) thin -> Out,
](
    var cap: _HandleOpCapture[InnerCap], mut env: R, ctx: RunContext
) raises MemoryError -> _HandlePendingOp[InnerOp, Out, mint]:
    var inner, inv = cap^.into_parts()
    var op = inner_factory(inner^, env, ctx)
    return _HandlePendingOp[InnerOp, Out, mint](op^, inv)


def _mint_http_handle[
    phase: Int, has_trailers: Bool, body_allowed: Bool
](inv: c_size_t) -> HttpResponseHandle[phase, has_trailers, body_allowed]:
    return HttpResponseHandle[phase, has_trailers, body_allowed](inv)


def _mint_ws_handle[phase: Int](inv: c_size_t) -> WsSessionHandle[phase]:
    return WsSessionHandle[phase](inv)


def _mint_lifespan_handle[phase: Int](inv: c_size_t) -> LifespanHandle[phase]:
    return LifespanHandle[phase](inv)


# ---------------------------------------------------------------------------
# 1. Linear HTTP Response Typestate
# ---------------------------------------------------------------------------


struct HttpResponseHandle[
    phase: Int = HTTP_UNSTARTED,
    has_trailers: Bool = False,
    body_allowed: Bool = True,
](Movable, UnsafeAuditedCapture):
    """Linear ASGI HTTP response handle enforcing valid event ordering at compile time.
    """

    var _invocation: c_size_t

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, invocation: c_size_t):
        self._invocation = invocation

    @staticmethod
    def begin(
        conn: AsgiConnection,
    ) -> HttpResponseHandle[HTTP_UNSTARTED, False, True]:
        return HttpResponseHandle[HTTP_UNSTARTED, False, True](
            conn.invocation_handle()
        )

    def complete_static[
        status: Int,
        content_type: StaticString,
        E: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
    ](
        deinit self,
        construction: EffectConstruction[E, R],
        native_error: def(AsgiError) thin -> E,
        body: StaticString,
    ) -> Effect[HttpResponseHandle[HTTP_DONE, False, True], E, R] where (
        Self.phase == HTTP_UNSTARTED
    ):
        """Atomic single-shot static response (1 FFI call). Rejects 1xx/204/205/304 and invalid headers at compile time.
        """
        var code = BodyStatus[status].raw()
        var headers = HeaderBuf[1]()
        _ = headers.push_static["content-type", content_type]()
        var inv = self._invocation
        comptime Out = HttpResponseHandle[HTTP_DONE, False, True]
        return Effect[Out, E, R].pending_once_reason_with_storage[
            _HandleOpCapture[_HttpCompleteCapture[E, 1]],
            _HandlePendingOp[
                _SendHttpCompleteOp[E, 1],
                Out,
                _mint_http_handle[HTTP_DONE, False, True],
            ],
            _make_handle_op_once[
                _HttpCompleteCapture[E, 1],
                _SendHttpCompleteOp[E, 1],
                R,
                _make_http_complete_op[E, R, 1],
                Out,
                _mint_http_handle[HTTP_DONE, False, True],
            ],
        ](
            construction,
            _HandleOpCapture[_HttpCompleteCapture[E, 1]](
                _HttpCompleteCapture[E, 1](
                    code, headers^, AsgiBytes.from_static(body), native_error
                ),
                inv,
            ),
        )

    def complete_bytes[
        status: Int,
        content_type: StaticString,
        E: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
    ](
        deinit self,
        construction: EffectConstruction[E, R],
        native_error: def(AsgiError) thin -> E,
        var body: AsgiBytes,
    ) -> Effect[HttpResponseHandle[HTTP_DONE, False, True], E, R] where (
        Self.phase == HTTP_UNSTARTED
    ):
        """Atomic single-shot zero-copy response from Mojo `AsgiPayloadSegment` or `StaticString`.
        """
        var code = BodyStatus[status].raw()
        var headers = HeaderBuf[1]()
        _ = headers.push_static["content-type", content_type]()
        var inv = self._invocation
        comptime Out = HttpResponseHandle[HTTP_DONE, False, True]
        return Effect[Out, E, R].pending_once_reason_with_storage[
            _HandleOpCapture[_HttpCompleteCapture[E, 1]],
            _HandlePendingOp[
                _SendHttpCompleteOp[E, 1],
                Out,
                _mint_http_handle[HTTP_DONE, False, True],
            ],
            _make_handle_op_once[
                _HttpCompleteCapture[E, 1],
                _SendHttpCompleteOp[E, 1],
                R,
                _make_http_complete_op[E, R, 1],
                Out,
                _mint_http_handle[HTTP_DONE, False, True],
            ],
        ](
            construction,
            _HandleOpCapture[_HttpCompleteCapture[E, 1]](
                _HttpCompleteCapture[E, 1](code, headers^, body^, native_error),
                inv,
            ),
        )

    def complete_empty[
        status: Int,
        E: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
        MaxHeaders: Int = 1,
    ](
        deinit self,
        construction: EffectConstruction[E, R],
        native_error: def(AsgiError) thin -> E,
        headers: HeaderBuf[MaxHeaders] = HeaderBuf[MaxHeaders](),
    ) -> Effect[HttpResponseHandle[HTTP_DONE, False, False], E, R] where (
        Self.phase == HTTP_UNSTARTED
    ):
        """Commit an empty HTTP response (valid for 204, 205, 304, or any 100..=599 status).
        """
        var code = HttpStatus[status].raw()
        var inv = self._invocation
        comptime Out = HttpResponseHandle[HTTP_DONE, False, False]
        return Effect[Out, E, R].pending_once_reason_with_storage[
            _HandleOpCapture[_HttpCompleteCapture[E, MaxHeaders]],
            _HandlePendingOp[
                _SendHttpCompleteOp[E, MaxHeaders],
                Out,
                _mint_http_handle[HTTP_DONE, False, False],
            ],
            _make_handle_op_once[
                _HttpCompleteCapture[E, MaxHeaders],
                _SendHttpCompleteOp[E, MaxHeaders],
                R,
                _make_http_complete_op[E, R, MaxHeaders],
                Out,
                _mint_http_handle[HTTP_DONE, False, False],
            ],
        ](
            construction,
            _HandleOpCapture[_HttpCompleteCapture[E, MaxHeaders]](
                _HttpCompleteCapture[E, MaxHeaders](
                    code, headers.copy(), AsgiBytes.empty(), native_error
                ),
                inv,
            ),
        )

    def start[
        status: Int,
        trailers: Bool,
        E: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
        MaxHeaders: Int = 1,
    ](
        deinit self,
        construction: EffectConstruction[E, R],
        native_error: def(AsgiError) thin -> E,
        headers: HeaderBuf[MaxHeaders] = HeaderBuf[MaxHeaders](),
    ) -> Effect[
        HttpResponseHandle[
            HTTP_STREAMING, trailers, not _is_bodyless_status(status)
        ],
        E,
        R,
    ] where (
        Self.phase == HTTP_UNSTARTED
    ):
        """Send `http.response.start`; records `trailers` and body allowance in the return type.
        """
        var code = HttpStatus[status].raw()
        var inv = self._invocation
        comptime AllowsBody = not _is_bodyless_status(status)
        comptime Out = HttpResponseHandle[HTTP_STREAMING, trailers, AllowsBody]
        return Effect[Out, E, R].pending_reason_with_storage[
            _HandleOpCapture[_HttpStartCapture[E, MaxHeaders]],
            _HandlePendingOp[
                _SendHttpStartOp[E, MaxHeaders],
                Out,
                _mint_http_handle[HTTP_STREAMING, trailers, AllowsBody],
            ],
            _make_handle_op[
                _HttpStartCapture[E, MaxHeaders],
                _SendHttpStartOp[E, MaxHeaders],
                R,
                _make_http_start_op[E, R, MaxHeaders],
                Out,
                _mint_http_handle[HTTP_STREAMING, trailers, AllowsBody],
            ],
        ](
            construction,
            _HandleOpCapture[_HttpStartCapture[E, MaxHeaders]](
                _HttpStartCapture[E, MaxHeaders](
                    code, headers.copy(), trailers, native_error
                ),
                inv,
            ),
        )

    def send_chunk[
        E: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
    ](
        deinit self,
        construction: EffectConstruction[E, R],
        native_error: def(AsgiError) thin -> E,
        var chunk: AsgiBytes,
    ) -> Effect[
        HttpResponseHandle[HTTP_STREAMING, Self.has_trailers, True], E, R
    ] where (
        Self.phase == HTTP_STREAMING and Self.body_allowed
    ):
        """Stream an intermediate body chunk (`more_body=True`); rejected on 204/304 or after finish.
        """
        var inv = self._invocation
        comptime Out = HttpResponseHandle[
            HTTP_STREAMING, Self.has_trailers, True
        ]
        return Effect[Out, E, R].pending_once_reason_with_storage[
            _HandleOpCapture[_HttpBodyCapture[E]],
            _HandlePendingOp[
                _SendHttpBodyOp[E],
                Out,
                _mint_http_handle[HTTP_STREAMING, Self.has_trailers, True],
            ],
            _make_handle_op_once[
                _HttpBodyCapture[E],
                _SendHttpBodyOp[E],
                R,
                _make_http_body_op[E, R],
                Out,
                _mint_http_handle[HTTP_STREAMING, Self.has_trailers, True],
            ],
        ](
            construction,
            _HandleOpCapture[_HttpBodyCapture[E]](
                _HttpBodyCapture[E](chunk^, True, native_error), inv
            ),
        )

    def finish_body[
        E: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
    ](
        deinit self,
        construction: EffectConstruction[E, R],
        native_error: def(AsgiError) thin -> E,
        var final_chunk: AsgiBytes = AsgiBytes.empty(),
    ) -> Effect[
        HttpResponseHandle[
            HTTP_AWAIT_TRAILERS if Self.has_trailers else HTTP_DONE,
            Self.has_trailers,
            True,
        ],
        E,
        R,
    ] where (
        Self.phase == HTTP_STREAMING and Self.body_allowed
    ):
        """Terminate HTTP body (`more_body=False`), transitioning to AWAIT_TRAILERS or DONE.
        """
        var inv = self._invocation
        comptime NextPhase = HTTP_AWAIT_TRAILERS if Self.has_trailers else HTTP_DONE
        comptime Out = HttpResponseHandle[NextPhase, Self.has_trailers, True]
        return Effect[Out, E, R].pending_once_reason_with_storage[
            _HandleOpCapture[_HttpBodyCapture[E]],
            _HandlePendingOp[
                _SendHttpBodyOp[E],
                Out,
                _mint_http_handle[NextPhase, Self.has_trailers, True],
            ],
            _make_handle_op_once[
                _HttpBodyCapture[E],
                _SendHttpBodyOp[E],
                R,
                _make_http_body_op[E, R],
                Out,
                _mint_http_handle[NextPhase, Self.has_trailers, True],
            ],
        ](
            construction,
            _HandleOpCapture[_HttpBodyCapture[E]](
                _HttpBodyCapture[E](final_chunk^, False, native_error), inv
            ),
        )

    def complete_file_range[
        E: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
        MaxHeaders: Int = 8,
    ](
        deinit self,
        construction: EffectConstruction[E, R],
        native_error: def(AsgiError) thin -> E,
        req: FileRangeRequest[MaxHeaders],
    ) -> Effect[HttpResponseHandle[HTTP_DONE, False, True], E, R] where (
        Self.phase == HTTP_UNSTARTED
    ):
        """Commit an RFC 9110 file-range response (`200`/`206`/`416`/`304`/`412`/`HEAD`).
        """
        var inv = self._invocation
        comptime Out = HttpResponseHandle[HTTP_DONE, False, True]
        return Effect[Out, E, R].pending_reason_with_storage[
            _HandleOpCapture[_FileRangeCapture[E, MaxHeaders]],
            _HandlePendingOp[
                _SendFileRangeOp[E, MaxHeaders],
                Out,
                _mint_http_handle[HTTP_DONE, False, True],
            ],
            _make_handle_op[
                _FileRangeCapture[E, MaxHeaders],
                _SendFileRangeOp[E, MaxHeaders],
                R,
                _make_file_range_op[E, R, MaxHeaders],
                Out,
                _mint_http_handle[HTTP_DONE, False, True],
            ],
        ](
            construction,
            _HandleOpCapture[_FileRangeCapture[E, MaxHeaders]](
                _FileRangeCapture[E, MaxHeaders](req.copy(), native_error),
                inv,
            ),
        )

    def send_sse[
        E: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
    ](
        deinit self,
        construction: EffectConstruction[E, R],
        native_error: def(AsgiError) thin -> E,
        record: SseRecord,
        policy: SsePolicy,
    ) -> Effect[
        HttpResponseHandle[HTTP_STREAMING, Self.has_trailers, True], E, R
    ] where (
        Self.phase == HTTP_STREAMING and Self.body_allowed
    ):
        """Encode and stream an intermediate SSE event (`more_body=True`) with full backpressure.
        """
        var inv = self._invocation
        comptime Out = HttpResponseHandle[
            HTTP_STREAMING, Self.has_trailers, True
        ]
        return Effect[Out, E, R].pending_reason_with_storage[
            _HandleOpCapture[_HttpSseCapture[E]],
            _HandlePendingOp[
                _SendHttpSseOp[E],
                Out,
                _mint_http_handle[HTTP_STREAMING, Self.has_trailers, True],
            ],
            _make_handle_op[
                _HttpSseCapture[E],
                _SendHttpSseOp[E],
                R,
                _make_http_sse_op[E, R],
                Out,
                _mint_http_handle[HTTP_STREAMING, Self.has_trailers, True],
            ],
        ](
            construction,
            _HandleOpCapture[_HttpSseCapture[E]](
                _HttpSseCapture[E](record.copy(), policy, True, native_error),
                inv,
            ),
        )

    def finish_sse[
        E: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
    ](
        deinit self,
        construction: EffectConstruction[E, R],
        native_error: def(AsgiError) thin -> E,
        record: SseRecord,
        policy: SsePolicy,
    ) -> Effect[
        HttpResponseHandle[
            HTTP_AWAIT_TRAILERS if Self.has_trailers else HTTP_DONE,
            Self.has_trailers,
            True,
        ],
        E,
        R,
    ] where (
        Self.phase == HTTP_STREAMING and Self.body_allowed
    ):
        """Encode and stream the final SSE event (`more_body=False`), closing the response body.
        """
        var inv = self._invocation
        comptime NextPhase = HTTP_AWAIT_TRAILERS if Self.has_trailers else HTTP_DONE
        comptime Out = HttpResponseHandle[NextPhase, Self.has_trailers, True]
        return Effect[Out, E, R].pending_reason_with_storage[
            _HandleOpCapture[_HttpSseCapture[E]],
            _HandlePendingOp[
                _SendHttpSseOp[E],
                Out,
                _mint_http_handle[NextPhase, Self.has_trailers, True],
            ],
            _make_handle_op[
                _HttpSseCapture[E],
                _SendHttpSseOp[E],
                R,
                _make_http_sse_op[E, R],
                Out,
                _mint_http_handle[NextPhase, Self.has_trailers, True],
            ],
        ](
            construction,
            _HandleOpCapture[_HttpSseCapture[E]](
                _HttpSseCapture[E](record.copy(), policy, False, native_error),
                inv,
            ),
        )

    def send_trailers[
        E: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
        MaxHeaders: Int,
    ](
        deinit self,
        construction: EffectConstruction[E, R],
        native_error: def(AsgiError) thin -> E,
        trailers: HeaderBuf[MaxHeaders],
    ) -> Effect[HttpResponseHandle[HTTP_DONE, False, True], E, R] where (
        Self.phase == HTTP_AWAIT_TRAILERS and Self.has_trailers
    ):
        """Send final HTTP trailers; only compiles if `start[..., trailers=True]` and `finish_body()` ran.
        """
        var inv = self._invocation
        comptime Out = HttpResponseHandle[HTTP_DONE, False, True]
        return Effect[Out, E, R].pending_reason_with_storage[
            _HandleOpCapture[_HttpTrailersCapture[E, MaxHeaders]],
            _HandlePendingOp[
                _SendHttpTrailersOp[E, MaxHeaders],
                Out,
                _mint_http_handle[HTTP_DONE, False, True],
            ],
            _make_handle_op[
                _HttpTrailersCapture[E, MaxHeaders],
                _SendHttpTrailersOp[E, MaxHeaders],
                R,
                _make_http_trailers_op[E, R, MaxHeaders],
                Out,
                _mint_http_handle[HTTP_DONE, False, True],
            ],
        ](
            construction,
            _HandleOpCapture[_HttpTrailersCapture[E, MaxHeaders]](
                _HttpTrailersCapture[E, MaxHeaders](
                    trailers.copy(), False, native_error
                ),
                inv,
            ),
        )


# ---------------------------------------------------------------------------
# 2. Linear WebSocket Session Typestate
# ---------------------------------------------------------------------------


struct WsSessionHandle[phase: Int = WS_CONNECTING](
    Movable, UnsafeAuditedCapture
):
    """Linear ASGI WebSocket session handle preventing sends before accept or after close.
    """

    var _invocation: c_size_t

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, invocation: c_size_t):
        self._invocation = invocation

    @staticmethod
    def begin(conn: AsgiConnection) -> WsSessionHandle[WS_CONNECTING]:
        return WsSessionHandle[WS_CONNECTING](conn.invocation_handle())

    def accept[
        E: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
        MaxHeaders: Int = 1,
    ](
        deinit self,
        construction: EffectConstruction[E, R],
        native_error: def(AsgiError) thin -> E,
        subprotocol: StaticString = "",
        headers: HeaderBuf[MaxHeaders] = HeaderBuf[MaxHeaders](),
    ) -> Effect[WsSessionHandle[WS_OPEN], E, R] where (
        Self.phase == WS_CONNECTING
    ):
        var inv = self._invocation
        comptime Out = WsSessionHandle[WS_OPEN]
        return Effect[Out, E, R].pending_reason_with_storage[
            _HandleOpCapture[_WsAcceptCapture[E, MaxHeaders]],
            _HandlePendingOp[
                _SendWsAcceptOp[E, MaxHeaders],
                Out,
                _mint_ws_handle[WS_OPEN],
            ],
            _make_handle_op[
                _WsAcceptCapture[E, MaxHeaders],
                _SendWsAcceptOp[E, MaxHeaders],
                R,
                _make_ws_accept_op[E, R, MaxHeaders],
                Out,
                _mint_ws_handle[WS_OPEN],
            ],
        ](
            construction,
            _HandleOpCapture[_WsAcceptCapture[E, MaxHeaders]](
                _WsAcceptCapture[E, MaxHeaders](
                    CAsgiSlice.from_static(subprotocol),
                    headers.copy(),
                    native_error,
                ),
                inv,
            ),
        )

    def deny[
        E: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
    ](
        deinit self,
        construction: EffectConstruction[E, R],
        native_error: def(AsgiError) thin -> E,
        code: UInt16,
        reason: StaticString = "",
    ) -> Effect[WsSessionHandle[WS_CLOSED], E, R] where (
        Self.phase == WS_CONNECTING
    ):
        var inv = self._invocation
        comptime Out = WsSessionHandle[WS_CLOSED]
        return Effect[Out, E, R].pending_reason_with_storage[
            _HandleOpCapture[_WsCloseCapture[E]],
            _HandlePendingOp[
                _SendWsCloseOp[E],
                Out,
                _mint_ws_handle[WS_CLOSED],
            ],
            _make_handle_op[
                _WsCloseCapture[E],
                _SendWsCloseOp[E],
                R,
                _make_ws_close_op[E, R],
                Out,
                _mint_ws_handle[WS_CLOSED],
            ],
        ](
            construction,
            _HandleOpCapture[_WsCloseCapture[E]](
                _WsCloseCapture[E](
                    code, CAsgiSlice.from_static(reason), native_error
                ),
                inv,
            ),
        )

    def send_text[
        E: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
    ](
        deinit self,
        construction: EffectConstruction[E, R],
        native_error: def(AsgiError) thin -> E,
        var body: AsgiBytes,
    ) -> Effect[WsSessionHandle[WS_OPEN], E, R] where (Self.phase == WS_OPEN):
        var inv = self._invocation
        comptime Out = WsSessionHandle[WS_OPEN]
        return Effect[Out, E, R].pending_once_reason_with_storage[
            _HandleOpCapture[_WsFrameCapture[E]],
            _HandlePendingOp[
                _SendWsFrameOp[E],
                Out,
                _mint_ws_handle[WS_OPEN],
            ],
            _make_handle_op_once[
                _WsFrameCapture[E],
                _SendWsFrameOp[E],
                R,
                _make_ws_frame_op[E, R],
                Out,
                _mint_ws_handle[WS_OPEN],
            ],
        ](
            construction,
            _HandleOpCapture[_WsFrameCapture[E]](
                _WsFrameCapture[E](True, body^, native_error), inv
            ),
        )

    def send_bytes[
        E: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
    ](
        deinit self,
        construction: EffectConstruction[E, R],
        native_error: def(AsgiError) thin -> E,
        var body: AsgiBytes,
    ) -> Effect[WsSessionHandle[WS_OPEN], E, R] where (Self.phase == WS_OPEN):
        var inv = self._invocation
        comptime Out = WsSessionHandle[WS_OPEN]
        return Effect[Out, E, R].pending_once_reason_with_storage[
            _HandleOpCapture[_WsFrameCapture[E]],
            _HandlePendingOp[
                _SendWsFrameOp[E],
                Out,
                _mint_ws_handle[WS_OPEN],
            ],
            _make_handle_op_once[
                _WsFrameCapture[E],
                _SendWsFrameOp[E],
                R,
                _make_ws_frame_op[E, R],
                Out,
                _mint_ws_handle[WS_OPEN],
            ],
        ](
            construction,
            _HandleOpCapture[_WsFrameCapture[E]](
                _WsFrameCapture[E](False, body^, native_error), inv
            ),
        )

    def close[
        code: Int,
        E: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
    ](
        deinit self,
        construction: EffectConstruction[E, R],
        native_error: def(AsgiError) thin -> E,
        reason: StaticString = "",
    ) -> Effect[WsSessionHandle[WS_CLOSED], E, R] where (Self.phase == WS_OPEN):
        comptime assert (
            code >= 1000 and code <= 4999
        ), "WebSocket close code must be in RFC 6455 range 1000..=4999"
        var inv = self._invocation
        comptime Out = WsSessionHandle[WS_CLOSED]
        return Effect[Out, E, R].pending_reason_with_storage[
            _HandleOpCapture[_WsCloseCapture[E]],
            _HandlePendingOp[
                _SendWsCloseOp[E],
                Out,
                _mint_ws_handle[WS_CLOSED],
            ],
            _make_handle_op[
                _WsCloseCapture[E],
                _SendWsCloseOp[E],
                R,
                _make_ws_close_op[E, R],
                Out,
                _mint_ws_handle[WS_CLOSED],
            ],
        ](
            construction,
            _HandleOpCapture[_WsCloseCapture[E]](
                _WsCloseCapture[E](
                    UInt16(code), CAsgiSlice.from_static(reason), native_error
                ),
                inv,
            ),
        )


# ---------------------------------------------------------------------------
# 3. Linear Lifespan Typestate
# ---------------------------------------------------------------------------


struct LifespanHandle[phase: Int = LIFESPAN_STARTING](
    Movable, UnsafeAuditedCapture
):
    """Linear ASGI lifespan handle enforcing startup before shutdown at compile time.
    """

    var _invocation: c_size_t

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, invocation: c_size_t):
        self._invocation = invocation

    @staticmethod
    def begin(conn: AsgiConnection) -> LifespanHandle[LIFESPAN_STARTING]:
        return LifespanHandle[LIFESPAN_STARTING](conn.invocation_handle())

    def startup_complete[
        E: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
    ](
        deinit self,
        construction: EffectConstruction[E, R],
        native_error: def(AsgiError) thin -> E,
    ) -> Effect[LifespanHandle[LIFESPAN_RUNNING], E, R] where (
        Self.phase == LIFESPAN_STARTING
    ):
        var inv = self._invocation
        comptime Out = LifespanHandle[LIFESPAN_RUNNING]
        return Effect[Out, E, R].pending_reason_with_storage[
            _HandleOpCapture[_LifespanCapture[E]],
            _HandlePendingOp[
                _SendLifespanOp[E],
                Out,
                _mint_lifespan_handle[LIFESPAN_RUNNING],
            ],
            _make_handle_op[
                _LifespanCapture[E],
                _SendLifespanOp[E],
                R,
                _make_lifespan_op[E, R],
                Out,
                _mint_lifespan_handle[LIFESPAN_RUNNING],
            ],
        ](
            construction,
            _HandleOpCapture[_LifespanCapture[E]](
                _LifespanCapture[E](
                    ASGI_LIFESPAN_STARTUP_COMPLETE,
                    CAsgiSlice.from_static(""),
                    native_error,
                ),
                inv,
            ),
        )

    def startup_failed[
        E: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
    ](
        deinit self,
        construction: EffectConstruction[E, R],
        native_error: def(AsgiError) thin -> E,
        message: StaticString,
    ) -> Effect[LifespanHandle[LIFESPAN_DONE], E, R] where (
        Self.phase == LIFESPAN_STARTING
    ):
        var inv = self._invocation
        comptime Out = LifespanHandle[LIFESPAN_DONE]
        return Effect[Out, E, R].pending_reason_with_storage[
            _HandleOpCapture[_LifespanCapture[E]],
            _HandlePendingOp[
                _SendLifespanOp[E],
                Out,
                _mint_lifespan_handle[LIFESPAN_DONE],
            ],
            _make_handle_op[
                _LifespanCapture[E],
                _SendLifespanOp[E],
                R,
                _make_lifespan_op[E, R],
                Out,
                _mint_lifespan_handle[LIFESPAN_DONE],
            ],
        ](
            construction,
            _HandleOpCapture[_LifespanCapture[E]](
                _LifespanCapture[E](
                    ASGI_LIFESPAN_STARTUP_FAILED,
                    CAsgiSlice.from_static(message),
                    native_error,
                ),
                inv,
            ),
        )

    def shutdown_complete[
        E: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
    ](
        deinit self,
        construction: EffectConstruction[E, R],
        native_error: def(AsgiError) thin -> E,
    ) -> Effect[LifespanHandle[LIFESPAN_DONE], E, R] where (
        Self.phase == LIFESPAN_RUNNING
    ):
        var inv = self._invocation
        comptime Out = LifespanHandle[LIFESPAN_DONE]
        return Effect[Out, E, R].pending_reason_with_storage[
            _HandleOpCapture[_LifespanCapture[E]],
            _HandlePendingOp[
                _SendLifespanOp[E],
                Out,
                _mint_lifespan_handle[LIFESPAN_DONE],
            ],
            _make_handle_op[
                _LifespanCapture[E],
                _SendLifespanOp[E],
                R,
                _make_lifespan_op[E, R],
                Out,
                _mint_lifespan_handle[LIFESPAN_DONE],
            ],
        ](
            construction,
            _HandleOpCapture[_LifespanCapture[E]](
                _LifespanCapture[E](
                    ASGI_LIFESPAN_SHUTDOWN_COMPLETE,
                    CAsgiSlice.from_static(""),
                    native_error,
                ),
                inv,
            ),
        )

    def shutdown_failed[
        E: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
    ](
        deinit self,
        construction: EffectConstruction[E, R],
        native_error: def(AsgiError) thin -> E,
        message: StaticString,
    ) -> Effect[LifespanHandle[LIFESPAN_DONE], E, R] where (
        Self.phase == LIFESPAN_RUNNING
    ):
        var inv = self._invocation
        comptime Out = LifespanHandle[LIFESPAN_DONE]
        return Effect[Out, E, R].pending_reason_with_storage[
            _HandleOpCapture[_LifespanCapture[E]],
            _HandlePendingOp[
                _SendLifespanOp[E],
                Out,
                _mint_lifespan_handle[LIFESPAN_DONE],
            ],
            _make_handle_op[
                _LifespanCapture[E],
                _SendLifespanOp[E],
                R,
                _make_lifespan_op[E, R],
                Out,
                _mint_lifespan_handle[LIFESPAN_DONE],
            ],
        ](
            construction,
            _HandleOpCapture[_LifespanCapture[E]](
                _LifespanCapture[E](
                    ASGI_LIFESPAN_SHUTDOWN_FAILED,
                    CAsgiSlice.from_static(message),
                    native_error,
                ),
                inv,
            ),
        )
