"""Conditional linear Mojo 1.3.0 ASGI 3.0 protocol typestate handles ("Pit of Success").

Every protocol handle is move-only (non-Copyable), native-enum phase-parameterized,
and conditionally linear (`Deinitable` ONLY in its terminal phase):
  - `HttpResponseHandle[phase: HttpPhase, has_trailers: Bool, body_allowed: Bool]`
    is `Deinitable` ONLY when `phase == .complete`.
  - `WebSocketHandle[phase: WsPhase]` is `Deinitable` ONLY when `phase == .closed`.
  - `LifespanHandle[phase: LifespanPhase]` is `Deinitable` ONLY when `phase == .done`.

Invalid protocol sequences AND abandoned incomplete handles cannot compile:
  - Leaving an `.unstarted`, `.started`, `.body_streaming`, or `.trailers_pending`
    `HttpResponseHandle` uncompleted fails compilation with the linear diagnostic.
  - Leaving a `.connecting` or `.open` `WebSocketHandle` unclosed fails compilation
    with the linear diagnostic.
  - Leaving a `.starting` or `.running` `LifespanHandle` unfinished fails compilation.
  - Double `http.response.start`, sending body before start or after completion,
    sending body bytes on bodyless statuses (`1xx`, `204`, `205`, `304`), sending
    trailers when `has_trailers=False` or before finishing body, or sending WebSocket
    frames before `accept()` or after `close()`/`deny()` are rejected at compile time.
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
from .file_range import (
    FileRangeRequest,
    _FileRangeCapture,
    _SendFileRangeOp,
    _make_file_range_op,
)
from .operations import (
    HeaderBuf,
    _HttpBodyCapture,
    _HttpCompleteCapture,
    _HttpTrailersCapture,
    _LifespanCapture,
    _SendHttpBodyOp,
    _SendHttpCompleteOp,
    _SendHttpTrailersOp,
    _SendLifespanOp,
    _SendWsCloseOp,
    _WsCloseCapture,
    _make_http_body_op,
    _make_http_complete_op,
    _make_http_trailers_op,
    _make_lifespan_op,
    _make_ws_close_op,
    asgi_receive,
    asgi_send_http_body,
    asgi_send_http_start,
    asgi_send_http_trailers,
    asgi_send_lifespan,
    asgi_send_ws_accept,
    asgi_send_ws_frame,
)
from .sse import (
    SsePolicy,
    SseRecord,
    _HttpSseCapture,
    _SendHttpSseOp,
    _make_http_sse_op,
    asgi_send_http_sse,
)
from .static_http import (
    BodyStatus,
    HttpStatus,
    _is_bodyless_status,
)
from .types import AsgiConnection, AsgiEvent


# ---------------------------------------------------------------------------
# 0. Native Mojo 1.3.0 Protocol Phase Enums
# ---------------------------------------------------------------------------


struct HttpPhase:
    """Compile-time HTTP response protocol phases for linear `HttpResponseHandle`."""

    comptime unstarted: Int = 0
    comptime started: Int = 1
    comptime body_streaming: Int = 2
    comptime trailers_pending: Int = 3
    comptime complete: Int = 4


struct WsPhase:
    """Compile-time WebSocket session phases for linear `WebSocketHandle`."""

    comptime connecting: Int = 0
    comptime open: Int = 1
    comptime closed: Int = 2


struct LifespanPhase:
    """Compile-time ASGI Lifespan 2.0 phases for linear `LifespanHandle`."""

    comptime starting: Int = 0
    comptime running: Int = 1
    comptime done: Int = 2


# ---------------------------------------------------------------------------
# Internal Terminal PendingOperation & Linear Continuation Trampolines
# ---------------------------------------------------------------------------


struct _HandlePendingOp[
    Inner: PendingOperation & UnsafeAuditedCapture,
    Out: Movable & Deinitable & UnsafeAuditedCapture,
    mint: def(c_size_t) thin -> Out,
](PendingOperation, UnsafeAuditedCapture):
    """Fused terminal handle-returning PendingOperation (zero extra map nodes).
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


struct _LinearContCapture[
    C: Movable & Deinitable,
](Movable, UnsafeAuditedCapture):
    """`Deinitable` trampoline capture delivering a fresh linear handle to a continuation.
    """

    var user_cap: Self.C
    var invocation: c_size_t

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.C]()

    def __init__(out self, var user_cap: Self.C, invocation: c_size_t):
        self.user_cap = user_cap^
        self.invocation = invocation

    def into_parts(deinit self) -> Tuple[Self.C, c_size_t]:
        return (self.user_cap^, self.invocation)


def _mint_http_handle[
    phase: Int, has_trailers: Bool, body_allowed: Bool
](inv: c_size_t) -> HttpResponseHandle[phase, has_trailers, body_allowed]:
    return HttpResponseHandle[phase, has_trailers, body_allowed](inv)


def _mint_ws_handle[phase: Int](inv: c_size_t) -> WebSocketHandle[phase]:
    return WebSocketHandle[phase](inv)


def _mint_lifespan_handle[
    phase: Int
](inv: c_size_t) -> LifespanHandle[phase]:
    return LifespanHandle[phase](inv)


def _run_http_continuation[
    NextPhase: Int,
    Trailers: Bool,
    BodyAllowed: Bool,
    C: Movable & Deinitable,
    B: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasAsgiRequest & Deinitable,
    cont: def(
        var C,
        var HttpResponseHandle[NextPhase, Trailers, BodyAllowed],
        mut R,
    ) thin -> Effect[B, E, R],
](
    var cap: _LinearContCapture[C],
    var _unit: NoneType,
    mut env: R,
) -> Effect[B, E, R]:
    var user_cap, inv = cap^.into_parts()
    var next_handle = HttpResponseHandle[NextPhase, Trailers, BodyAllowed](inv)
    return cont(user_cap^, next_handle^, env)


def _run_ws_continuation[
    NextPhase: Int,
    C: Movable & Deinitable,
    B: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasAsgiRequest & Deinitable,
    cont: def(var C, var WebSocketHandle[NextPhase], mut R) thin -> Effect[
        B, E, R
    ],
](
    var cap: _LinearContCapture[C],
    var _unit: NoneType,
    mut env: R,
) -> Effect[B, E, R]:
    var user_cap, inv = cap^.into_parts()
    var next_ws = WebSocketHandle[NextPhase](inv)
    return cont(user_cap^, next_ws^, env)


def _run_ws_recv_continuation[
    C: Movable & Deinitable,
    B: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasAsgiRequest & Deinitable,
    cont: def(
        var C, var WebSocketHandle[WsPhase.open], var AsgiEvent, mut R
    ) thin -> Effect[B, E, R],
](
    var cap: _LinearContCapture[C],
    var ev: AsgiEvent,
    mut env: R,
) -> Effect[B, E, R]:
    var user_cap, inv = cap^.into_parts()
    var ws = WebSocketHandle[WsPhase.open](inv)
    return cont(user_cap^, ws^, ev^, env)


def _run_lifespan_continuation[
    NextPhase: Int,
    C: Movable & Deinitable,
    B: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasAsgiRequest & Deinitable,
    cont: def(var C, var LifespanHandle[NextPhase], mut R) thin -> Effect[
        B, E, R
    ],
](
    var cap: _LinearContCapture[C],
    var _unit: NoneType,
    mut env: R,
) -> Effect[B, E, R]:
    var user_cap, inv = cap^.into_parts()
    var next_ls = LifespanHandle[NextPhase](inv)
    return cont(user_cap^, next_ls^, env)


def _run_lifespan_recv_continuation[
    C: Movable & Deinitable,
    B: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasAsgiRequest & Deinitable,
    cont: def(
        var C, var LifespanHandle[LifespanPhase.running], var AsgiEvent, mut R
    ) thin -> Effect[B, E, R],
](
    var cap: _LinearContCapture[C],
    var ev: AsgiEvent,
    mut env: R,
) -> Effect[B, E, R]:
    var user_cap, inv = cap^.into_parts()
    var running = LifespanHandle[LifespanPhase.running](inv)
    return cont(user_cap^, running^, ev^, env)


# ---------------------------------------------------------------------------
# 1. Conditional Linear HTTP Response Typestate
# ---------------------------------------------------------------------------


struct HttpResponseHandle[
    phase: Int = HttpPhase.unstarted,
    has_trailers: Bool = False,
    body_allowed: Bool = True,
](
    Movable,
    UnsafeAuditedCapture,
    Deinitable where phase == HttpPhase.complete else (
        "HttpResponseHandle must be completed with send_body(more_body=False), "
        "complete_*(), or finish_trailers() before leaving scope"
    ),
):
    """Conditional linear ASGI HTTP response handle enforcing valid protocol completion at compile time.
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
    ) -> HttpResponseHandle[HttpPhase.unstarted, False, True]:
        return HttpResponseHandle[HttpPhase.unstarted, False, True](
            conn.invocation_handle()
        )

    def abort(deinit self):
        """Explicitly discard an incomplete response handle on an unrecoverable refusal path.

        Rust's host runner observes uncommitted or aborted exits through `AsgiPolicy`.
        """
        _ = self._invocation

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
    ) -> Effect[HttpResponseHandle[HttpPhase.complete, False, True], E, R] where (
        Self.phase == HttpPhase.unstarted
    ):
        """Atomic single-shot static response (1 FFI call). Rejects 1xx/204/205/304 and invalid headers at compile time.
        """
        var code = BodyStatus[status].raw()
        var headers = HeaderBuf[1]()
        _ = headers.push_static["content-type", content_type]()
        var inv = self._invocation
        comptime Out = HttpResponseHandle[HttpPhase.complete, False, True]
        return Effect[Out, E, R].pending_once_reason_with_storage[
            _HandleOpCapture[_HttpCompleteCapture[E, 1]],
            _HandlePendingOp[
                _SendHttpCompleteOp[E, 1],
                Out,
                _mint_http_handle[HttpPhase.complete, False, True],
            ],
            _make_handle_op_once[
                _HttpCompleteCapture[E, 1],
                _SendHttpCompleteOp[E, 1],
                R,
                _make_http_complete_op[E, R, 1],
                Out,
                _mint_http_handle[HttpPhase.complete, False, True],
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
    ) -> Effect[HttpResponseHandle[HttpPhase.complete, False, True], E, R] where (
        Self.phase == HttpPhase.unstarted
    ):
        """Atomic single-shot zero-copy response from Mojo `AsgiPayloadSegment` or `StaticString`.
        """
        var code = BodyStatus[status].raw()
        var headers = HeaderBuf[1]()
        _ = headers.push_static["content-type", content_type]()
        var inv = self._invocation
        comptime Out = HttpResponseHandle[HttpPhase.complete, False, True]
        return Effect[Out, E, R].pending_once_reason_with_storage[
            _HandleOpCapture[_HttpCompleteCapture[E, 1]],
            _HandlePendingOp[
                _SendHttpCompleteOp[E, 1],
                Out,
                _mint_http_handle[HttpPhase.complete, False, True],
            ],
            _make_handle_op_once[
                _HttpCompleteCapture[E, 1],
                _SendHttpCompleteOp[E, 1],
                R,
                _make_http_complete_op[E, R, 1],
                Out,
                _mint_http_handle[HttpPhase.complete, False, True],
            ],
        ](
            construction,
            _HandleOpCapture[_HttpCompleteCapture[E, 1]](
                _HttpCompleteCapture[E, 1](code, headers^, body^, native_error),
                inv,
            ),
        )

    def complete_headers_and_bytes[
        E: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
        MaxHeaders: Int,
    ](
        deinit self,
        construction: EffectConstruction[E, R],
        native_error: def(AsgiError) thin -> E,
        status: UInt16,
        headers: HeaderBuf[MaxHeaders],
        var body: AsgiBytes,
    ) -> Effect[HttpResponseHandle[HttpPhase.complete, False, True], E, R] where (
        Self.phase == HttpPhase.unstarted
    ):
        """Atomic single-shot response with runtime HTTP status, custom headers, and owned/static bytes.
        """
        var inv = self._invocation
        comptime Out = HttpResponseHandle[HttpPhase.complete, False, True]
        return Effect[Out, E, R].pending_once_reason_with_storage[
            _HandleOpCapture[_HttpCompleteCapture[E, MaxHeaders]],
            _HandlePendingOp[
                _SendHttpCompleteOp[E, MaxHeaders],
                Out,
                _mint_http_handle[HttpPhase.complete, False, True],
            ],
            _make_handle_op_once[
                _HttpCompleteCapture[E, MaxHeaders],
                _SendHttpCompleteOp[E, MaxHeaders],
                R,
                _make_http_complete_op[E, R, MaxHeaders],
                Out,
                _mint_http_handle[HttpPhase.complete, False, True],
            ],
        ](
            construction,
            _HandleOpCapture[_HttpCompleteCapture[E, MaxHeaders]](
                _HttpCompleteCapture[E, MaxHeaders](
                    status, headers.copy(), body^, native_error
                ),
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
    ) -> Effect[
        HttpResponseHandle[HttpPhase.complete, False, False], E, R
    ] where (Self.phase == HttpPhase.unstarted):
        """Commit an empty HTTP response (valid for 204, 205, 304, or any 100..=599 status).
        """
        var code = HttpStatus[status].raw()
        var inv = self._invocation
        comptime Out = HttpResponseHandle[HttpPhase.complete, False, False]
        return Effect[Out, E, R].pending_once_reason_with_storage[
            _HandleOpCapture[_HttpCompleteCapture[E, MaxHeaders]],
            _HandlePendingOp[
                _SendHttpCompleteOp[E, MaxHeaders],
                Out,
                _mint_http_handle[HttpPhase.complete, False, False],
            ],
            _make_handle_op_once[
                _HttpCompleteCapture[E, MaxHeaders],
                _SendHttpCompleteOp[E, MaxHeaders],
                R,
                _make_http_complete_op[E, R, MaxHeaders],
                Out,
                _mint_http_handle[HttpPhase.complete, False, False],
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

    def complete_file_range[
        E: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
        MaxHeaders: Int = 8,
    ](
        deinit self,
        construction: EffectConstruction[E, R],
        native_error: def(AsgiError) thin -> E,
        req: FileRangeRequest[MaxHeaders],
    ) -> Effect[HttpResponseHandle[HttpPhase.complete, False, True], E, R] where (
        Self.phase == HttpPhase.unstarted
    ):
        """Commit an RFC 9110 file-range response (`200`/`206`/`416`/`304`/`412`/`HEAD`).
        """
        var inv = self._invocation
        comptime Out = HttpResponseHandle[HttpPhase.complete, False, True]
        return Effect[Out, E, R].pending_reason_with_storage[
            _HandleOpCapture[_FileRangeCapture[E, MaxHeaders]],
            _HandlePendingOp[
                _SendFileRangeOp[E, MaxHeaders],
                Out,
                _mint_http_handle[HttpPhase.complete, False, True],
            ],
            _make_handle_op[
                _FileRangeCapture[E, MaxHeaders],
                _SendFileRangeOp[E, MaxHeaders],
                R,
                _make_file_range_op[E, R, MaxHeaders],
                Out,
                _mint_http_handle[HttpPhase.complete, False, True],
            ],
        ](
            construction,
            _HandleOpCapture[_FileRangeCapture[E, MaxHeaders]](
                _FileRangeCapture[E, MaxHeaders](req.copy(), native_error),
                inv,
            ),
        )

    def start[
        status: Int,
        trailers: Bool,
        C: Movable & Deinitable,
        B: Movable & Deinitable,
        E: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
        cont: def(
            var C,
            var HttpResponseHandle[
                HttpPhase.started,
                trailers,
                status >= 200 and status != 204 and status != 205 and status != 304,
            ],
            mut R,
        ) thin -> Effect[B, E, R],
        MaxHeaders: Int = 1,
    ](
        deinit self,
        construction: EffectConstruction[E, R],
        native_error: def(AsgiError) thin -> E,
        var capture: C,
        headers: HeaderBuf[MaxHeaders] = HeaderBuf[MaxHeaders](),
    ) -> Effect[B, E, R] where (Self.phase == HttpPhase.unstarted):
        """Send `http.response.start` and deliver linear `HttpResponseHandle[.started, ...]` to `cont`.
        """
        var code = HttpStatus[status].raw()
        var inv = self._invocation
        comptime AllowsBody = (
            status >= 200 and status != 204 and status != 205 and status != 304
        )
        return asgi_send_http_start[E, R, MaxHeaders](
            construction, native_error, code, headers, trailers
        ).flat_map_once_with_storage[
            _LinearContCapture[C],
            B,
            _run_http_continuation[
                HttpPhase.started, trailers, AllowsBody, C, B, E, R, cont
            ],
        ](construction, _LinearContCapture[C](capture^, inv))

    def send_body[
        more_body: Bool,
        E: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
    ](
        deinit self,
        construction: EffectConstruction[E, R],
        native_error: def(AsgiError) thin -> E,
        var chunk: AsgiBytes = AsgiBytes.empty(),
    ) -> Effect[HttpResponseHandle[HttpPhase.complete, False, True], E, R] where (
        (Self.phase == HttpPhase.started or Self.phase == HttpPhase.body_streaming)
        and Self.body_allowed
        and not more_body
        and not Self.has_trailers
    ):
        """Send final HTTP body chunk (`more_body=False`) without trailers, completing the handle.
        """
        var inv = self._invocation
        comptime Out = HttpResponseHandle[HttpPhase.complete, False, True]
        return Effect[Out, E, R].pending_once_reason_with_storage[
            _HandleOpCapture[_HttpBodyCapture[E]],
            _HandlePendingOp[
                _SendHttpBodyOp[E],
                Out,
                _mint_http_handle[HttpPhase.complete, False, True],
            ],
            _make_handle_op_once[
                _HttpBodyCapture[E],
                _SendHttpBodyOp[E],
                R,
                _make_http_body_op[E, R],
                Out,
                _mint_http_handle[HttpPhase.complete, False, True],
            ],
        ](
            construction,
            _HandleOpCapture[_HttpBodyCapture[E]](
                _HttpBodyCapture[E](chunk^, False, native_error), inv
            ),
        )

    def send_body[
        more_body: Bool,
        C: Movable & Deinitable,
        B: Movable & Deinitable,
        E: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
        cont: def(
            var C,
            var HttpResponseHandle[
                HttpPhase.body_streaming if more_body else HttpPhase.trailers_pending,
                Self.has_trailers,
                True,
            ],
            mut R,
        ) thin -> Effect[B, E, R],
    ](
        deinit self,
        construction: EffectConstruction[E, R],
        native_error: def(AsgiError) thin -> E,
        var chunk: AsgiBytes,
        var capture: C,
    ) -> Effect[B, E, R] where (
        (Self.phase == HttpPhase.started or Self.phase == HttpPhase.body_streaming)
        and Self.body_allowed
        and (more_body or Self.has_trailers)
    ):
        """Send an HTTP body chunk and deliver the linear next-phase handle to `cont`.
        """
        var inv = self._invocation
        comptime NextPhase = (
            HttpPhase.body_streaming if more_body else HttpPhase.trailers_pending
        )
        return asgi_send_http_body[E, R](
            construction, native_error, chunk^, more_body
        ).flat_map_once_with_storage[
            _LinearContCapture[C],
            B,
            _run_http_continuation[
                NextPhase, Self.has_trailers, True, C, B, E, R, cont
            ],
        ](construction, _LinearContCapture[C](capture^, inv))

    def send_chunk[
        C: Movable & Deinitable,
        B: Movable & Deinitable,
        E: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
        cont: def(
            var C,
            var HttpResponseHandle[
                HttpPhase.body_streaming, Self.has_trailers, True
            ],
            mut R,
        ) thin -> Effect[B, E, R],
    ](
        deinit self,
        construction: EffectConstruction[E, R],
        native_error: def(AsgiError) thin -> E,
        var chunk: AsgiBytes,
        var capture: C,
    ) -> Effect[B, E, R] where (
        (Self.phase == HttpPhase.started or Self.phase == HttpPhase.body_streaming)
        and Self.body_allowed
    ):
        """Stream an intermediate body chunk (`more_body=True`); rejected on 204/304 or after completion.
        """
        return self^.send_body[True, C, B, E, R, cont](
            construction, native_error, chunk^, capture^
        )

    def finish_body[
        E: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
    ](
        deinit self,
        construction: EffectConstruction[E, R],
        native_error: def(AsgiError) thin -> E,
        var final_chunk: AsgiBytes = AsgiBytes.empty(),
    ) -> Effect[HttpResponseHandle[HttpPhase.complete, False, True], E, R] where (
        (Self.phase == HttpPhase.started or Self.phase == HttpPhase.body_streaming)
        and Self.body_allowed
        and not Self.has_trailers
    ):
        """Terminate HTTP body (`more_body=False`) when `has_trailers=False`, returning completed handle.
        """
        return self^.send_body[False, E, R](
            construction, native_error, final_chunk^
        )

    def finish_body_for_trailers[
        C: Movable & Deinitable,
        B: Movable & Deinitable,
        E: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
        cont: def(
            var C,
            var HttpResponseHandle[HttpPhase.trailers_pending, True, True],
            mut R,
        ) thin -> Effect[B, E, R],
    ](
        deinit self,
        construction: EffectConstruction[E, R],
        native_error: def(AsgiError) thin -> E,
        var capture: C,
        var final_chunk: AsgiBytes = AsgiBytes.empty(),
    ) -> Effect[B, E, R] where (
        (Self.phase == HttpPhase.started or Self.phase == HttpPhase.body_streaming)
        and Self.body_allowed
        and Self.has_trailers
    ):
        """Terminate HTTP body (`more_body=False`) when `has_trailers=True`, delivering `.trailers_pending` to `cont`.
        """
        var inv = self._invocation
        return asgi_send_http_body[E, R](
            construction, native_error, final_chunk^, False
        ).flat_map_once_with_storage[
            _LinearContCapture[C],
            B,
            _run_http_continuation[
                HttpPhase.trailers_pending, True, True, C, B, E, R, cont
            ],
        ](construction, _LinearContCapture[C](capture^, inv))

    def complete_bodyless[
        E: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
    ](
        deinit self,
        construction: EffectConstruction[E, R],
        native_error: def(AsgiError) thin -> E,
    ) -> Effect[
        HttpResponseHandle[HttpPhase.complete, False, False], E, R
    ] where (
        Self.phase == HttpPhase.started and not Self.body_allowed and not Self.has_trailers
    ):
        """Finish a bodyless response (`1xx`, `204`, `205`, `304`) started via `start[status, False]`.
        """
        var inv = self._invocation
        comptime Out = HttpResponseHandle[HttpPhase.complete, False, False]
        return Effect[Out, E, R].pending_once_reason_with_storage[
            _HandleOpCapture[_HttpBodyCapture[E]],
            _HandlePendingOp[
                _SendHttpBodyOp[E],
                Out,
                _mint_http_handle[HttpPhase.complete, False, False],
            ],
            _make_handle_op_once[
                _HttpBodyCapture[E],
                _SendHttpBodyOp[E],
                R,
                _make_http_body_op[E, R],
                Out,
                _mint_http_handle[HttpPhase.complete, False, False],
            ],
        ](
            construction,
            _HandleOpCapture[_HttpBodyCapture[E]](
                _HttpBodyCapture[E](AsgiBytes.empty(), False, native_error),
                inv,
            ),
        )

    def send_sse[
        C: Movable & Deinitable,
        B: Movable & Deinitable,
        E: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
        cont: def(
            var C,
            var HttpResponseHandle[
                HttpPhase.body_streaming, Self.has_trailers, True
            ],
            mut R,
        ) thin -> Effect[B, E, R],
    ](
        deinit self,
        construction: EffectConstruction[E, R],
        native_error: def(AsgiError) thin -> E,
        record: SseRecord,
        policy: SsePolicy,
        var capture: C,
    ) -> Effect[B, E, R] where (
        (Self.phase == HttpPhase.started or Self.phase == HttpPhase.body_streaming)
        and Self.body_allowed
    ):
        """Encode and stream an intermediate SSE event (`more_body=True`) with linear continuation.
        """
        var inv = self._invocation
        return asgi_send_http_sse[E, R](
            construction, native_error, record, policy, True
        ).flat_map_once_with_storage[
            _LinearContCapture[C],
            B,
            _run_http_continuation[
                HttpPhase.body_streaming, Self.has_trailers, True, C, B, E, R, cont
            ],
        ](construction, _LinearContCapture[C](capture^, inv))

    def finish_sse[
        E: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
    ](
        deinit self,
        construction: EffectConstruction[E, R],
        native_error: def(AsgiError) thin -> E,
        record: SseRecord,
        policy: SsePolicy,
    ) -> Effect[HttpResponseHandle[HttpPhase.complete, False, True], E, R] where (
        (Self.phase == HttpPhase.started or Self.phase == HttpPhase.body_streaming)
        and Self.body_allowed
        and not Self.has_trailers
    ):
        """Encode and stream the final SSE event (`more_body=False`), completing the handle.
        """
        var inv = self._invocation
        comptime Out = HttpResponseHandle[HttpPhase.complete, False, True]
        return Effect[Out, E, R].pending_reason_with_storage[
            _HandleOpCapture[_HttpSseCapture[E]],
            _HandlePendingOp[
                _SendHttpSseOp[E],
                Out,
                _mint_http_handle[HttpPhase.complete, False, True],
            ],
            _make_handle_op[
                _HttpSseCapture[E],
                _SendHttpSseOp[E],
                R,
                _make_http_sse_op[E, R],
                Out,
                _mint_http_handle[HttpPhase.complete, False, True],
            ],
        ](
            construction,
            _HandleOpCapture[_HttpSseCapture[E]](
                _HttpSseCapture[E](record.copy(), policy, False, native_error),
                inv,
            ),
        )

    def finish_sse_for_trailers[
        C: Movable & Deinitable,
        B: Movable & Deinitable,
        E: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
        cont: def(
            var C,
            var HttpResponseHandle[HttpPhase.trailers_pending, True, True],
            mut R,
        ) thin -> Effect[B, E, R],
    ](
        deinit self,
        construction: EffectConstruction[E, R],
        native_error: def(AsgiError) thin -> E,
        record: SseRecord,
        policy: SsePolicy,
        var capture: C,
    ) -> Effect[B, E, R] where (
        (Self.phase == HttpPhase.started or Self.phase == HttpPhase.body_streaming)
        and Self.body_allowed
        and Self.has_trailers
    ):
        """Encode and stream the final SSE event (`more_body=False`), delivering `.trailers_pending` to `cont`.
        """
        var inv = self._invocation
        return asgi_send_http_sse[E, R](
            construction, native_error, record, policy, False
        ).flat_map_once_with_storage[
            _LinearContCapture[C],
            B,
            _run_http_continuation[
                HttpPhase.trailers_pending, True, True, C, B, E, R, cont
            ],
        ](construction, _LinearContCapture[C](capture^, inv))

    def send_trailers_chunk[
        C: Movable & Deinitable,
        B: Movable & Deinitable,
        E: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
        MaxHeaders: Int,
        cont: def(
            var C,
            var HttpResponseHandle[HttpPhase.trailers_pending, True, True],
            mut R,
        ) thin -> Effect[B, E, R],
    ](
        deinit self,
        construction: EffectConstruction[E, R],
        native_error: def(AsgiError) thin -> E,
        trailers: HeaderBuf[MaxHeaders],
        var capture: C,
    ) -> Effect[B, E, R] where (
        Self.phase == HttpPhase.trailers_pending and Self.has_trailers
    ):
        """Send intermediate HTTP trailers (`more_trailers=True`), staying in `.trailers_pending`.
        """
        var inv = self._invocation
        return asgi_send_http_trailers[E, R, MaxHeaders](
            construction, native_error, trailers, True
        ).flat_map_once_with_storage[
            _LinearContCapture[C],
            B,
            _run_http_continuation[
                HttpPhase.trailers_pending, True, True, C, B, E, R, cont
            ],
        ](construction, _LinearContCapture[C](capture^, inv))

    def finish_trailers[
        E: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
        MaxHeaders: Int,
    ](
        deinit self,
        construction: EffectConstruction[E, R],
        native_error: def(AsgiError) thin -> E,
        trailers: HeaderBuf[MaxHeaders],
    ) -> Effect[HttpResponseHandle[HttpPhase.complete, False, True], E, R] where (
        Self.phase == HttpPhase.trailers_pending and Self.has_trailers
    ):
        """Send final HTTP trailers (`more_trailers=False`), completing the handle.
        """
        var inv = self._invocation
        comptime Out = HttpResponseHandle[HttpPhase.complete, False, True]
        return Effect[Out, E, R].pending_reason_with_storage[
            _HandleOpCapture[_HttpTrailersCapture[E, MaxHeaders]],
            _HandlePendingOp[
                _SendHttpTrailersOp[E, MaxHeaders],
                Out,
                _mint_http_handle[HttpPhase.complete, False, True],
            ],
            _make_handle_op[
                _HttpTrailersCapture[E, MaxHeaders],
                _SendHttpTrailersOp[E, MaxHeaders],
                R,
                _make_http_trailers_op[E, R, MaxHeaders],
                Out,
                _mint_http_handle[HttpPhase.complete, False, True],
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
# 2. Conditional Linear WebSocket Session Typestate
# ---------------------------------------------------------------------------


struct WebSocketHandle[phase: Int = WsPhase.connecting](
    Movable,
    UnsafeAuditedCapture,
    Deinitable where phase == WsPhase.closed else (
        "WebSocketHandle must be closed with close() before leaving scope"
    ),
):
    """Conditional linear ASGI WebSocket handle preventing sends before accept, after close, or unclosed drops.
    """

    var _invocation: c_size_t

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, invocation: c_size_t):
        self._invocation = invocation

    @staticmethod
    def begin(conn: AsgiConnection) -> WebSocketHandle[WsPhase.connecting]:
        return WebSocketHandle[WsPhase.connecting](conn.invocation_handle())

    def abort(deinit self):
        """Explicitly discard an unclosed WebSocket handle on an unrecoverable refusal path.
        """
        _ = self._invocation

    def accept[
        C: Movable & Deinitable,
        B: Movable & Deinitable,
        E: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
        cont: def(
            var C, var WebSocketHandle[WsPhase.open], mut R
        ) thin -> Effect[B, E, R],
        MaxHeaders: Int = 1,
    ](
        deinit self,
        construction: EffectConstruction[E, R],
        native_error: def(AsgiError) thin -> E,
        var capture: C,
        subprotocol: StaticString = "",
        headers: HeaderBuf[MaxHeaders] = HeaderBuf[MaxHeaders](),
    ) -> Effect[B, E, R] where (Self.phase == WsPhase.connecting):
        """Accept the WebSocket upgrade and deliver linear `WebSocketHandle[.open]` to `cont`.
        """
        var inv = self._invocation
        return asgi_send_ws_accept[E, R, MaxHeaders](
            construction, native_error, subprotocol, headers
        ).flat_map_once_with_storage[
            _LinearContCapture[C],
            B,
            _run_ws_continuation[WsPhase.open, C, B, E, R, cont],
        ](construction, _LinearContCapture[C](capture^, inv))

    def deny[
        E: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
    ](
        deinit self,
        construction: EffectConstruction[E, R],
        native_error: def(AsgiError) thin -> E,
        code: UInt16,
        reason: StaticString = "",
    ) -> Effect[WebSocketHandle[WsPhase.closed], E, R] where (
        Self.phase == WsPhase.connecting
    ):
        """Reject the WebSocket upgrade, transitioning directly to `.closed`."""
        var inv = self._invocation
        comptime Out = WebSocketHandle[WsPhase.closed]
        return Effect[Out, E, R].pending_reason_with_storage[
            _HandleOpCapture[_WsCloseCapture[E]],
            _HandlePendingOp[
                _SendWsCloseOp[E],
                Out,
                _mint_ws_handle[WsPhase.closed],
            ],
            _make_handle_op[
                _WsCloseCapture[E],
                _SendWsCloseOp[E],
                R,
                _make_ws_close_op[E, R],
                Out,
                _mint_ws_handle[WsPhase.closed],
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

    def receive[
        C: Movable & Deinitable,
        B: Movable & Deinitable,
        E: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
        cont: def(
            var C, var WebSocketHandle[WsPhase.open], var AsgiEvent, mut R
        ) thin -> Effect[B, E, R],
    ](
        deinit self,
        construction: EffectConstruction[E, R],
        native_error: def(AsgiError) thin -> E,
        var capture: C,
    ) -> Effect[B, E, R] where (Self.phase == WsPhase.open):
        """Receive the next WebSocket event while threading linear `WebSocketHandle[.open]` into `cont`.
        """
        var inv = self._invocation
        return asgi_receive[E, R](
            construction, native_error
        ).flat_map_once_with_storage[
            _LinearContCapture[C],
            B,
            _run_ws_recv_continuation[C, B, E, R, cont],
        ](construction, _LinearContCapture[C](capture^, inv))

    def send_text[
        C: Movable & Deinitable,
        B: Movable & Deinitable,
        E: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
        cont: def(
            var C, var WebSocketHandle[WsPhase.open], mut R
        ) thin -> Effect[B, E, R],
    ](
        deinit self,
        construction: EffectConstruction[E, R],
        native_error: def(AsgiError) thin -> E,
        var body: AsgiBytes,
        var capture: C,
    ) -> Effect[B, E, R] where (Self.phase == WsPhase.open):
        """Send a UTF-8 WebSocket text frame and deliver linear `WebSocketHandle[.open]` to `cont`.
        """
        var inv = self._invocation
        return asgi_send_ws_frame[E, R](
            construction, native_error, True, body^
        ).flat_map_once_with_storage[
            _LinearContCapture[C],
            B,
            _run_ws_continuation[WsPhase.open, C, B, E, R, cont],
        ](construction, _LinearContCapture[C](capture^, inv))

    def send_bytes[
        C: Movable & Deinitable,
        B: Movable & Deinitable,
        E: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
        cont: def(
            var C, var WebSocketHandle[WsPhase.open], mut R
        ) thin -> Effect[B, E, R],
    ](
        deinit self,
        construction: EffectConstruction[E, R],
        native_error: def(AsgiError) thin -> E,
        var body: AsgiBytes,
        var capture: C,
    ) -> Effect[B, E, R] where (Self.phase == WsPhase.open):
        """Send a binary WebSocket frame and deliver linear `WebSocketHandle[.open]` to `cont`.
        """
        var inv = self._invocation
        return asgi_send_ws_frame[E, R](
            construction, native_error, False, body^
        ).flat_map_once_with_storage[
            _LinearContCapture[C],
            B,
            _run_ws_continuation[WsPhase.open, C, B, E, R, cont],
        ](construction, _LinearContCapture[C](capture^, inv))

    def close[
        code: Int,
        E: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
    ](
        deinit self,
        construction: EffectConstruction[E, R],
        native_error: def(AsgiError) thin -> E,
        reason: StaticString = "",
    ) -> Effect[WebSocketHandle[WsPhase.closed], E, R] where (
        Self.phase == WsPhase.open
    ):
        """Close the WebSocket session with a compile-time-validated RFC 6455 close code.
        """
        comptime assert (
            code >= 1000 and code <= 4999
        ), "WebSocket close code must be in RFC 6455 range 1000..=4999"
        return self^.close_runtime[E, R](
            construction, native_error, UInt16(code), reason
        )

    def close_runtime[
        E: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
    ](
        deinit self,
        construction: EffectConstruction[E, R],
        native_error: def(AsgiError) thin -> E,
        code: UInt16,
        reason: StaticString = "",
    ) -> Effect[WebSocketHandle[WsPhase.closed], E, R] where (
        Self.phase == WsPhase.open
    ):
        """Close the WebSocket session with a runtime close code, returning `.closed`.
        """
        var inv = self._invocation
        comptime Out = WebSocketHandle[WsPhase.closed]
        return Effect[Out, E, R].pending_reason_with_storage[
            _HandleOpCapture[_WsCloseCapture[E]],
            _HandlePendingOp[
                _SendWsCloseOp[E],
                Out,
                _mint_ws_handle[WsPhase.closed],
            ],
            _make_handle_op[
                _WsCloseCapture[E],
                _SendWsCloseOp[E],
                R,
                _make_ws_close_op[E, R],
                Out,
                _mint_ws_handle[WsPhase.closed],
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


# ---------------------------------------------------------------------------
# 3. Conditional Linear Lifespan Typestate
# ---------------------------------------------------------------------------


struct LifespanHandle[phase: Int = LifespanPhase.starting](
    Movable,
    UnsafeAuditedCapture,
    Deinitable where phase == LifespanPhase.done else (
        "LifespanHandle must be completed with startup_failed(), "
        "shutdown_complete(), or shutdown_failed() before leaving scope"
    ),
):
    """Conditional linear ASGI lifespan handle enforcing startup before shutdown at compile time.
    """

    var _invocation: c_size_t

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, invocation: c_size_t):
        self._invocation = invocation

    @staticmethod
    def begin(conn: AsgiConnection) -> LifespanHandle[LifespanPhase.starting]:
        return LifespanHandle[LifespanPhase.starting](conn.invocation_handle())

    def abort(deinit self):
        """Explicitly discard an unfinished lifespan handle on an unrecoverable refusal path.
        """
        _ = self._invocation

    def startup_complete[
        C: Movable & Deinitable,
        B: Movable & Deinitable,
        E: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
        cont: def(
            var C, var LifespanHandle[LifespanPhase.running], mut R
        ) thin -> Effect[B, E, R],
    ](
        deinit self,
        construction: EffectConstruction[E, R],
        native_error: def(AsgiError) thin -> E,
        var capture: C,
    ) -> Effect[B, E, R] where (Self.phase == LifespanPhase.starting):
        """Send `lifespan.startup.complete` and deliver linear `LifespanHandle[.running]` to `cont`.
        """
        var inv = self._invocation
        return asgi_send_lifespan[E, R](
            construction, native_error, ASGI_LIFESPAN_STARTUP_COMPLETE, ""
        ).flat_map_once_with_storage[
            _LinearContCapture[C],
            B,
            _run_lifespan_continuation[LifespanPhase.running, C, B, E, R, cont],
        ](construction, _LinearContCapture[C](capture^, inv))

    def startup_failed[
        E: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
    ](
        deinit self,
        construction: EffectConstruction[E, R],
        native_error: def(AsgiError) thin -> E,
        message: StaticString,
    ) -> Effect[LifespanHandle[LifespanPhase.done], E, R] where (
        Self.phase == LifespanPhase.starting
    ):
        """Send `lifespan.startup.failed`, completing the lifespan handle."""
        var inv = self._invocation
        comptime Out = LifespanHandle[LifespanPhase.done]
        return Effect[Out, E, R].pending_reason_with_storage[
            _HandleOpCapture[_LifespanCapture[E]],
            _HandlePendingOp[
                _SendLifespanOp[E],
                Out,
                _mint_lifespan_handle[LifespanPhase.done],
            ],
            _make_handle_op[
                _LifespanCapture[E],
                _SendLifespanOp[E],
                R,
                _make_lifespan_op[E, R],
                Out,
                _mint_lifespan_handle[LifespanPhase.done],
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

    def receive_shutdown[
        C: Movable & Deinitable,
        B: Movable & Deinitable,
        E: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
        cont: def(
            var C,
            var LifespanHandle[LifespanPhase.running],
            var AsgiEvent,
            mut R,
        ) thin -> Effect[B, E, R],
    ](
        deinit self,
        construction: EffectConstruction[E, R],
        native_error: def(AsgiError) thin -> E,
        var capture: C,
    ) -> Effect[B, E, R] where (Self.phase == LifespanPhase.running):
        """Await `lifespan.shutdown` while threading linear `LifespanHandle[.running]` into `cont`.
        """
        var inv = self._invocation
        return asgi_receive[E, R](
            construction, native_error
        ).flat_map_once_with_storage[
            _LinearContCapture[C],
            B,
            _run_lifespan_recv_continuation[C, B, E, R, cont],
        ](construction, _LinearContCapture[C](capture^, inv))

    def shutdown_complete[
        E: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
    ](
        deinit self,
        construction: EffectConstruction[E, R],
        native_error: def(AsgiError) thin -> E,
    ) -> Effect[LifespanHandle[LifespanPhase.done], E, R] where (
        Self.phase == LifespanPhase.running
    ):
        """Send `lifespan.shutdown.complete`, completing the lifespan handle."""
        var inv = self._invocation
        comptime Out = LifespanHandle[LifespanPhase.done]
        return Effect[Out, E, R].pending_reason_with_storage[
            _HandleOpCapture[_LifespanCapture[E]],
            _HandlePendingOp[
                _SendLifespanOp[E],
                Out,
                _mint_lifespan_handle[LifespanPhase.done],
            ],
            _make_handle_op[
                _LifespanCapture[E],
                _SendLifespanOp[E],
                R,
                _make_lifespan_op[E, R],
                Out,
                _mint_lifespan_handle[LifespanPhase.done],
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
    ) -> Effect[LifespanHandle[LifespanPhase.done], E, R] where (
        Self.phase == LifespanPhase.running
    ):
        """Send `lifespan.shutdown.failed`, completing the lifespan handle."""
        var inv = self._invocation
        comptime Out = LifespanHandle[LifespanPhase.done]
        return Effect[Out, E, R].pending_reason_with_storage[
            _HandleOpCapture[_LifespanCapture[E]],
            _HandlePendingOp[
                _SendLifespanOp[E],
                Out,
                _mint_lifespan_handle[LifespanPhase.done],
            ],
            _make_handle_op[
                _LifespanCapture[E],
                _SendLifespanOp[E],
                R,
                _make_lifespan_op[E, R],
                Out,
                _mint_lifespan_handle[LifespanPhase.done],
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
