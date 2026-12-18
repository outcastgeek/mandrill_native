"""Ergonomic `@mpkgs/mer` Server-Sent Events (`Last-Event-ID` cursor, typed event builder,
and conditional linear streaming handle) delegating 100% of framing and backpressure to `asgi.sse`.

Zero hand-rolled SSE framing, zero magic limits: every `SsePolicy` frame/cursor capacity is
explicitly supplied by the consumer and all encoded buffers live inside consumer-owned `R`
regional memory (`RegionAllocator` / `PreparedMemory`).
"""

from effect import (
    Effect,
    EffectConstruction,
    RegionAllocation,
    RegionAllocator,
)
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from asgi import (
    AsgiBytes,
    AsgiConnection,
    AsgiError,
    AsgiScope,
    HasAsgiRequest,
    HeaderBuf,
    HttpPhase,
    HttpResponseHandle,
    SSE_CONTENT_TYPE,
    SsePolicy,
    SseRecord,
    asgi_send_http_sse,
    encode_sse_record,
    encode_sse_record_bytes,
    encode_sse_record_string,
    read_sse_cursor,
)


# ---------------------------------------------------------------------------
# 1. Ergonomic SSE Event Builder (delegating 100% to `asgi.SseRecord`)
# ---------------------------------------------------------------------------


@fieldwise_init
struct MerSseEvent(
    Copyable, Equatable, Movable, UnsafeAuditedCapture, Writable
):
    """Typed Server-Sent Event builder wrapping `asgi.SseRecord` (zero custom framing).
    """

    var _record: SseRecord

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    @staticmethod
    def data(payload: StaticString) -> Self:
        """Create an SSE event carrying static UTF-8 `data:` bytes."""
        return Self(SseRecord.data_only(payload))

    @staticmethod
    def from_string(payload: String) -> Self:
        """Create an SSE event carrying owned UTF-8 `data:` text."""
        return Self(SseRecord.from_string(payload))

    @staticmethod
    def from_bytes(payload: Span[mut=False, UInt8, _]) -> Self:
        """Create an SSE event carrying UTF-8 `data:` bytes from a span."""
        return Self(
            SseRecord.from_string(String(StringSpan(unsafe_from_utf8=payload)))
        )

    @staticmethod
    def from_asgi_record(record: SseRecord) -> Self:
        """Wrap an existing `asgi.SseRecord` without copying framing logic."""
        return Self(record.copy())

    def with_event(self, event: StaticString) -> Self:
        """Set the SSE `event:` type name (validated by `effect_server::SseRecord`).
        """
        return Self(self._record.with_event(event))

    def with_event_string(self, event: String) -> Self:
        """Set the SSE `event:` type name from a dynamic UTF-8 `String`."""
        var next = self._record.copy()
        next.has_event = True
        next.event = event.copy()
        return Self(next^)

    def with_id(self, id: StaticString) -> Self:
        """Set the SSE `id:` replay cursor field."""
        return Self(self._record.with_id(id))

    def with_id_string(self, id: String) -> Self:
        """Set the SSE `id:` replay cursor field from a dynamic UTF-8 `String`.
        """
        var next = self._record.copy()
        next.has_id = True
        next.id = id.copy()
        return Self(next^)

    def with_retry_ms(self, retry_ms: UInt64) -> Self:
        """Set the SSE `retry:` client reconnection interval in milliseconds."""
        return Self(self._record.with_retry_ms(retry_ms))

    def has_event(self) -> Bool:
        return self._record.has_event

    def has_id(self) -> Bool:
        return self._record.has_id

    def has_retry(self) -> Bool:
        return self._record.has_retry

    def event_name(self) -> Optional[String]:
        if self._record.has_event:
            return self._record.event.copy()
        return None

    def event_id(self) -> Optional[String]:
        if self._record.has_id:
            return self._record.id.copy()
        return None

    def retry_interval_ms(self) -> Optional[UInt64]:
        if self._record.has_retry:
            return self._record.retry_ms
        return None

    def data_string(self) -> String:
        return self._record.data.copy()

    def to_asgi_record(self) -> SseRecord:
        """Return the underlying `asgi.SseRecord` for framing/transmission."""
        return self._record.copy()

    def encode(
        self, policy: SsePolicy, allocator: RegionAllocator
    ) raises AsgiError -> RegionAllocation:
        """Encode this event into consumer's `RegionAllocator` via `asgi.encode_sse_record`.
        """
        return encode_sse_record(self._record, policy, allocator)

    def encode_bytes(
        self, policy: SsePolicy, allocator: RegionAllocator
    ) raises AsgiError -> AsgiBytes:
        """Encode this event into zero-copy `AsgiBytes` backed by `allocator`.
        """
        return encode_sse_record_bytes(self._record, policy, allocator)

    def encode_string(
        self, policy: SsePolicy, allocator: RegionAllocator
    ) raises AsgiError -> String:
        """Encode this event into a UTF-8 `String` staged through `allocator`.
        """
        return encode_sse_record_string(self._record, policy, allocator)

    def __eq__(self, other: Self) -> Bool:
        return (
            self._record.has_event == other._record.has_event
            and self._record.event == other._record.event
            and self._record.has_id == other._record.has_id
            and self._record.id == other._record.id
            and self._record.has_retry == other._record.has_retry
            and self._record.retry_ms == other._record.retry_ms
            and self._record.data == other._record.data
        )

    def write_to(self, mut writer: Some[Writer]):
        writer.write("MerSseEvent(")
        if self._record.has_event:
            writer.write("event=", self._record.event, ", ")
        if self._record.has_id:
            writer.write("id=", self._record.id, ", ")
        if self._record.has_retry:
            writer.write("retry_ms=", self._record.retry_ms, ", ")
        writer.write("data_bytes=", self._record.data.byte_length(), ")")


# ---------------------------------------------------------------------------
# 2. Cursor & Direct Effect Helpers
# ---------------------------------------------------------------------------


def read_sse_cursor_string(
    scope: AsgiScope, policy: SsePolicy, allocator: RegionAllocator
) raises AsgiError -> Optional[String]:
    """Read and validate `Last-Event-ID` on `scope` as a UTF-8 `String` via `asgi.read_sse_cursor`.
    """
    var maybe = read_sse_cursor(scope, policy, allocator)
    if case .some(ref alloc) = maybe:
        if len(alloc) == 0:
            return String("")
        return String(StringSpan(unsafe_from_utf8=alloc.as_span()))
    return None


def mer_send_sse_event[
    Err: Movable & Deinitable, R: HasAsgiRequest & Deinitable
](
    construction: EffectConstruction[Err, R],
    native_error: def(AsgiError) thin -> Err,
    event: MerSseEvent,
    policy: SsePolicy,
    more_body: Bool = True,
) -> Effect[NoneType, Err, R]:
    """Encode and stream one `MerSseEvent` over a started HTTP response via `asgi.asgi_send_http_sse`.
    """
    return asgi_send_http_sse[Err, R](
        construction,
        native_error,
        event.to_asgi_record(),
        policy,
        more_body,
    )


# ---------------------------------------------------------------------------
# 3. Conditional Linear `MerSseStream` Typestate Wrapper
# ---------------------------------------------------------------------------


struct _SseContCap[C: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    var policy: SsePolicy
    var inner: Self.C

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.C]()

    def __init__(out self, policy: SsePolicy, var inner: Self.C):
        self.policy = policy
        self.inner = inner^

    def into_parts(deinit self) -> Tuple[SsePolicy, Self.C]:
        return (self.policy, self.inner^)


def _adapt_sse_cont[
    NextPhase: Int,
    has_trailers: Bool,
    C: Movable & Deinitable,
    B: Movable & Deinitable,
    Err: Movable & Deinitable,
    R: HasAsgiRequest & Deinitable,
    cont: def(
        var C, var MerSseStream[NextPhase, has_trailers], mut R
    ) thin -> Effect[B, Err, R],
](
    var cap: _SseContCap[C],
    var handle: HttpResponseHandle[NextPhase, has_trailers, True],
    mut env: R,
) -> Effect[B, Err, R]:
    var policy, inner = cap^.into_parts()
    var stream = MerSseStream[NextPhase, has_trailers](handle^, policy)
    return cont(inner^, stream^, env)


struct MerSseStream[
    phase: Int = HttpPhase.started,
    has_trailers: Bool = False,
](
    Movable,
    UnsafeAuditedCapture,
    Deinitable where phase == HttpPhase.complete else (
        "MerSseStream is linear and must be finished via finish(),"
        " finish_with_event(), finish_with_record(), or abort() before leaving"
        " scope"
    ),
):
    """Conditional linear Server-Sent Events stream wrapping linear `HttpResponseHandle`.

    Enforces valid SSE lifecycle transitions at compile time via continuation-passing:
    - `start` / `start_with_headers` / `begin` transitions `.unstarted` -> `.started`.
    - `send_event` / `send_record` consumes `self` and delivers `.body_streaming` to `cont`.
    - `finish` / `finish_with_event` / `finish_with_record` completes the HTTP body and
      returns terminal `HttpResponseHandle[HttpPhase.complete, False, True]` (or delivers
      `.trailers_pending` when `has_trailers=True`).
    """

    var _handle: HttpResponseHandle[Self.phase, Self.has_trailers, True]
    var _policy: SsePolicy

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        var handle: HttpResponseHandle[Self.phase, Self.has_trailers, True],
        policy: SsePolicy,
    ):
        self._handle = handle^
        self._policy = policy

    @staticmethod
    def from_handle(
        var handle: HttpResponseHandle[Self.phase, Self.has_trailers, True],
        policy: SsePolicy,
    ) -> Self:
        """Adopt an already-started linear `HttpResponseHandle` with consumer `policy`."""
        return Self(handle^, policy)

    def abort(deinit self):
        """Explicitly discard an unfinished linear SSE stream on an unrecoverable refusal path."""
        self._handle^.abort()

    @staticmethod
    def start[
        C: Movable & Deinitable,
        B: Movable & Deinitable,
        Err: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
        cont: def(
            var C, var MerSseStream[HttpPhase.started, Self.has_trailers], mut R
        ) thin -> Effect[B, Err, R],
    ](
        var handle: HttpResponseHandle[HttpPhase.unstarted, False, True],
        construction: EffectConstruction[Err, R],
        native_error: def(AsgiError) thin -> Err,
        policy: SsePolicy,
        var capture: C,
    ) -> Effect[B, Err, R]:
        """Start an HTTP 200 SSE stream (`text/event-stream; charset=utf-8`, `cache-control: no-cache`)."""
        var headers = HeaderBuf[2]()
        _ = headers.push_static["content-type", SSE_CONTENT_TYPE]()
        _ = headers.push_static["cache-control", "no-cache"]()
        return handle^.start[
            200,
            Self.has_trailers,
            _SseContCap[C],
            B,
            Err,
            R,
            _adapt_sse_cont[HttpPhase.started, Self.has_trailers, C, B, Err, R, cont],
            2,
        ](
            construction,
            native_error,
            _SseContCap[C](policy, capture^),
            headers,
        )

    @staticmethod
    def start_with_headers[
        C: Movable & Deinitable,
        B: Movable & Deinitable,
        Err: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
        MaxHeaders: Int,
        cont: def(
            var C, var MerSseStream[HttpPhase.started, Self.has_trailers], mut R
        ) thin -> Effect[B, Err, R],
    ](
        var handle: HttpResponseHandle[HttpPhase.unstarted, False, True],
        construction: EffectConstruction[Err, R],
        native_error: def(AsgiError) thin -> Err,
        policy: SsePolicy,
        headers: HeaderBuf[MaxHeaders],
        var capture: C,
    ) -> Effect[B, Err, R]:
        """Start an HTTP 200 SSE stream with caller-constructed `HeaderBuf[MaxHeaders]`."""
        return handle^.start[
            200,
            Self.has_trailers,
            _SseContCap[C],
            B,
            Err,
            R,
            _adapt_sse_cont[HttpPhase.started, Self.has_trailers, C, B, Err, R, cont],
            MaxHeaders,
        ](
            construction,
            native_error,
            _SseContCap[C](policy, capture^),
            headers,
        )

    @staticmethod
    def begin[
        C: Movable & Deinitable,
        B: Movable & Deinitable,
        Err: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
        cont: def(
            var C, var MerSseStream[HttpPhase.started, Self.has_trailers], mut R
        ) thin -> Effect[B, Err, R],
    ](
        conn: AsgiConnection,
        construction: EffectConstruction[Err, R],
        native_error: def(AsgiError) thin -> Err,
        policy: SsePolicy,
        var capture: C,
    ) -> Effect[B, Err, R]:
        """Begin an HTTP 200 SSE stream directly from a bound `AsgiConnection`."""
        return Self.start[C, B, Err, R, cont](
            HttpResponseHandle[HttpPhase.unstarted, False, True].begin(conn),
            construction,
            native_error,
            policy,
            capture^,
        )

    @staticmethod
    def last_event_id(
        scope: AsgiScope, policy: SsePolicy, allocator: RegionAllocator
    ) raises AsgiError -> Optional[RegionAllocation]:
        """Read and validate `Last-Event-ID` on `scope` via `asgi.read_sse_cursor`."""
        return read_sse_cursor(scope, policy, allocator)

    @staticmethod
    def last_event_id_string(
        scope: AsgiScope, policy: SsePolicy, allocator: RegionAllocator
    ) raises AsgiError -> Optional[String]:
        """Read and validate `Last-Event-ID` on `scope` as a UTF-8 `String`."""
        return read_sse_cursor_string(scope, policy, allocator)

    def policy(self) -> SsePolicy:
        return self._policy

    def read_cursor(
        self, scope: AsgiScope, allocator: RegionAllocator
    ) raises AsgiError -> Optional[RegionAllocation]:
        return read_sse_cursor(scope, self._policy, allocator)

    def read_cursor_string(
        self, scope: AsgiScope, allocator: RegionAllocator
    ) raises AsgiError -> Optional[String]:
        return read_sse_cursor_string(scope, self._policy, allocator)

    def into_handle(
        deinit self,
    ) -> HttpResponseHandle[Self.phase, Self.has_trailers, True]:
        """Unwrap the underlying linear `HttpResponseHandle`."""
        return self._handle^

    def send_event[
        C: Movable & Deinitable,
        B: Movable & Deinitable,
        Err: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
        cont: def(
            var C,
            var MerSseStream[HttpPhase.body_streaming, Self.has_trailers],
            mut R,
        ) thin -> Effect[B, Err, R],
    ](
        deinit self,
        construction: EffectConstruction[Err, R],
        native_error: def(AsgiError) thin -> Err,
        event: MerSseEvent,
        var capture: C,
    ) -> Effect[B, Err, R] where (
        Self.phase == HttpPhase.started or Self.phase == HttpPhase.body_streaming
    ):
        """Encode and stream an intermediate `MerSseEvent` (`more_body=True`) with full backpressure."""
        var policy = self._policy
        return self._handle^.send_sse[
            _SseContCap[C],
            B,
            Err,
            R,
            _adapt_sse_cont[
                HttpPhase.body_streaming, Self.has_trailers, C, B, Err, R, cont
            ],
        ](
            construction,
            native_error,
            event.to_asgi_record(),
            policy,
            _SseContCap[C](policy, capture^),
        )

    def send_record[
        C: Movable & Deinitable,
        B: Movable & Deinitable,
        Err: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
        cont: def(
            var C,
            var MerSseStream[HttpPhase.body_streaming, Self.has_trailers],
            mut R,
        ) thin -> Effect[B, Err, R],
    ](
        deinit self,
        construction: EffectConstruction[Err, R],
        native_error: def(AsgiError) thin -> Err,
        record: SseRecord,
        var capture: C,
    ) -> Effect[B, Err, R] where (
        Self.phase == HttpPhase.started or Self.phase == HttpPhase.body_streaming
    ):
        """Encode and stream an intermediate `SseRecord` (`more_body=True`) with full backpressure."""
        var policy = self._policy
        return self._handle^.send_sse[
            _SseContCap[C],
            B,
            Err,
            R,
            _adapt_sse_cont[
                HttpPhase.body_streaming, Self.has_trailers, C, B, Err, R, cont
            ],
        ](
            construction,
            native_error,
            record,
            policy,
            _SseContCap[C](policy, capture^),
        )

    def finish[
        Err: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
    ](
        deinit self,
        construction: EffectConstruction[Err, R],
        native_error: def(AsgiError) thin -> Err,
    ) -> Effect[
        HttpResponseHandle[HttpPhase.complete, False, True], Err, R
    ] where (
        (Self.phase == HttpPhase.started or Self.phase == HttpPhase.body_streaming)
        and not Self.has_trailers
    ):
        """Close the SSE stream (`more_body=False` with empty final chunk), returning `.complete`."""
        return self._handle^.finish_body[Err, R](construction, native_error)

    def finish_for_trailers[
        C: Movable & Deinitable,
        B: Movable & Deinitable,
        Err: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
        cont: def(
            var C,
            var HttpResponseHandle[HttpPhase.trailers_pending, True, True],
            mut R,
        ) thin -> Effect[B, Err, R],
    ](
        deinit self,
        construction: EffectConstruction[Err, R],
        native_error: def(AsgiError) thin -> Err,
        var capture: C,
    ) -> Effect[B, Err, R] where (
        (Self.phase == HttpPhase.started or Self.phase == HttpPhase.body_streaming)
        and Self.has_trailers
    ):
        """Close the SSE body (`more_body=False`) when `has_trailers=True`, delivering `.trailers_pending`."""
        return self._handle^.finish_body_for_trailers[C, B, Err, R, cont](
            construction, native_error, capture^
        )

    def finish_with_event[
        Err: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
    ](
        deinit self,
        construction: EffectConstruction[Err, R],
        native_error: def(AsgiError) thin -> Err,
        event: MerSseEvent,
    ) -> Effect[
        HttpResponseHandle[HttpPhase.complete, False, True], Err, R
    ] where (
        (Self.phase == HttpPhase.started or Self.phase == HttpPhase.body_streaming)
        and not Self.has_trailers
    ):
        """Encode and stream a final `MerSseEvent` (`more_body=False`), returning `.complete`."""
        var policy = self._policy
        return self._handle^.finish_sse[Err, R](
            construction, native_error, event.to_asgi_record(), policy
        )

    def finish_with_record[
        Err: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
    ](
        deinit self,
        construction: EffectConstruction[Err, R],
        native_error: def(AsgiError) thin -> Err,
        record: SseRecord,
    ) -> Effect[
        HttpResponseHandle[HttpPhase.complete, False, True], Err, R
    ] where (
        (Self.phase == HttpPhase.started or Self.phase == HttpPhase.body_streaming)
        and not Self.has_trailers
    ):
        """Encode and stream a final `SseRecord` (`more_body=False`), returning `.complete`."""
        var policy = self._policy
        return self._handle^.finish_sse[Err, R](
            construction, native_error, record, policy
        )
