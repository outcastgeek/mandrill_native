"""Ergonomic `@mpkgs/mer` Server-Sent Events (`Last-Event-ID` cursor, typed event builder,
and linear streaming handle) delegating 100% of framing and backpressure to `asgi.sse`.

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
from effect.core.capture import UnsafeAuditedCapture
from asgi import (
    AsgiBytes,
    AsgiConnection,
    AsgiError,
    AsgiScope,
    HTTP_AWAIT_TRAILERS,
    HTTP_DONE,
    HTTP_STREAMING,
    HTTP_UNSTARTED,
    HasAsgiRequest,
    HeaderBuf,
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
# 3. Linear `MerSseStream` Typestate Wrapper
# ---------------------------------------------------------------------------


from std.builtin.rebind import rebind_var
from asgi.typestate import _is_bodyless_status


def _wrap_sse_stream_started[
    has_trailers: Bool
](
    policy: SsePolicy,
    var handle: HttpResponseHandle[
        HTTP_STREAMING, has_trailers, not _is_bodyless_status(200)
    ],
) -> MerSseStream[has_trailers]:
    return MerSseStream[has_trailers](
        rebind_var[HttpResponseHandle[HTTP_STREAMING, has_trailers, True]](
            handle^
        ),
        policy,
    )


def _wrap_sse_stream[
    has_trailers: Bool
](
    policy: SsePolicy,
    var handle: HttpResponseHandle[HTTP_STREAMING, has_trailers, True],
) -> MerSseStream[has_trailers]:
    return MerSseStream[has_trailers](handle^, policy)


struct MerSseStream[has_trailers: Bool = False](Movable, UnsafeAuditedCapture):
    """Linear Server-Sent Events stream wrapping `HttpResponseHandle[HTTP_STREAMING]` + `SsePolicy`.

    Enforces valid SSE lifecycle transitions at compile time:
    - `start` / `start_with_headers` / `begin` transitions `HTTP_UNSTARTED` -> `MerSseStream`.
    - `send_event` / `send_record` consumes `self` and yields the next linear `MerSseStream`.
    - `finish` / `finish_with_event` / `finish_with_record` closes the HTTP body and returns
      the linear terminal `HttpResponseHandle` (`HTTP_AWAIT_TRAILERS` or `HTTP_DONE`).
    - `read_cursor` / `last_event_id` delegates `Last-Event-ID` parsing directly to
      `asgi.read_sse_cursor` under the consumer's explicit `SsePolicy`.
    """

    var _handle: HttpResponseHandle[HTTP_STREAMING, Self.has_trailers, True]
    var _policy: SsePolicy

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        var handle: HttpResponseHandle[HTTP_STREAMING, Self.has_trailers, True],
        policy: SsePolicy,
    ):
        self._handle = handle^
        self._policy = policy

    @staticmethod
    def from_handle(
        var handle: HttpResponseHandle[HTTP_STREAMING, Self.has_trailers, True],
        policy: SsePolicy,
    ) -> Self:
        """Adopt an already-started `HttpResponseHandle[HTTP_STREAMING]` with consumer `policy`.
        """
        return Self(handle^, policy)

    @staticmethod
    def start[
        Err: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
    ](
        var handle: HttpResponseHandle[HTTP_UNSTARTED, False, True],
        construction: EffectConstruction[Err, R],
        native_error: def(AsgiError) thin -> Err,
        policy: SsePolicy,
    ) -> Effect[MerSseStream[Self.has_trailers], Err, R]:
        """Start an HTTP 200 SSE stream (`content-type: text/event-stream; charset=utf-8`,
        `cache-control: no-cache`) from an unstarted linear handle.
        """
        var headers = HeaderBuf[2]()
        _ = headers.push_static["content-type", SSE_CONTENT_TYPE]()
        _ = headers.push_static["cache-control", "no-cache"]()
        return handle^.start[200, Self.has_trailers, Err, R, 2](
            construction, native_error, headers
        ).map_with_storage[
            SsePolicy,
            MerSseStream[Self.has_trailers],
            _wrap_sse_stream_started[Self.has_trailers],
        ](
            construction, policy
        )

    @staticmethod
    def start_with_headers[
        Err: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
        MaxHeaders: Int,
    ](
        var handle: HttpResponseHandle[HTTP_UNSTARTED, False, True],
        construction: EffectConstruction[Err, R],
        native_error: def(AsgiError) thin -> Err,
        policy: SsePolicy,
        headers: HeaderBuf[MaxHeaders],
    ) -> Effect[MerSseStream[Self.has_trailers], Err, R]:
        """Start an HTTP 200 SSE stream with caller-constructed `HeaderBuf[MaxHeaders]`.
        """
        return handle^.start[200, Self.has_trailers, Err, R, MaxHeaders](
            construction, native_error, headers
        ).map_with_storage[
            SsePolicy,
            MerSseStream[Self.has_trailers],
            _wrap_sse_stream_started[Self.has_trailers],
        ](
            construction, policy
        )

    @staticmethod
    def begin[
        Err: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
    ](
        conn: AsgiConnection,
        construction: EffectConstruction[Err, R],
        native_error: def(AsgiError) thin -> Err,
        policy: SsePolicy,
    ) -> Effect[MerSseStream[Self.has_trailers], Err, R]:
        """Begin an HTTP 200 SSE stream directly from a bound `AsgiConnection`.
        """
        return Self.start[Err, R](
            HttpResponseHandle[HTTP_UNSTARTED, False, True].begin(conn),
            construction,
            native_error,
            policy,
        )

    @staticmethod
    def last_event_id(
        scope: AsgiScope, policy: SsePolicy, allocator: RegionAllocator
    ) raises AsgiError -> Optional[RegionAllocation]:
        """Read and validate `Last-Event-ID` on `scope` via `asgi.read_sse_cursor`.
        """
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
        """Read and validate `Last-Event-ID` on `scope` using this stream's `SsePolicy`.
        """
        return read_sse_cursor(scope, self._policy, allocator)

    def read_cursor_string(
        self, scope: AsgiScope, allocator: RegionAllocator
    ) raises AsgiError -> Optional[String]:
        """Read and validate `Last-Event-ID` on `scope` as a `String` using this stream's `SsePolicy`.
        """
        return read_sse_cursor_string(scope, self._policy, allocator)

    def into_handle(
        deinit self,
    ) -> HttpResponseHandle[HTTP_STREAMING, Self.has_trailers, True]:
        """Unwrap the underlying linear `HttpResponseHandle[HTTP_STREAMING]`."""
        return self._handle^

    def send_event[
        Err: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
    ](
        deinit self,
        construction: EffectConstruction[Err, R],
        native_error: def(AsgiError) thin -> Err,
        event: MerSseEvent,
    ) -> Effect[MerSseStream[Self.has_trailers], Err, R]:
        """Encode and stream an intermediate `MerSseEvent` (`more_body=True`) with full backpressure.
        """
        var policy = self._policy
        return self._handle^.send_sse[Err, R](
            construction, native_error, event.to_asgi_record(), policy
        ).map_with_storage[
            SsePolicy,
            MerSseStream[Self.has_trailers],
            _wrap_sse_stream[Self.has_trailers],
        ](
            construction, policy
        )

    def send_record[
        Err: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
    ](
        deinit self,
        construction: EffectConstruction[Err, R],
        native_error: def(AsgiError) thin -> Err,
        record: SseRecord,
    ) -> Effect[MerSseStream[Self.has_trailers], Err, R]:
        """Encode and stream an intermediate `SseRecord` (`more_body=True`) with full backpressure.
        """
        var policy = self._policy
        return self._handle^.send_sse[Err, R](
            construction, native_error, record, policy
        ).map_with_storage[
            SsePolicy,
            MerSseStream[Self.has_trailers],
            _wrap_sse_stream[Self.has_trailers],
        ](
            construction, policy
        )

    def finish[
        Err: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
    ](
        deinit self,
        construction: EffectConstruction[Err, R],
        native_error: def(AsgiError) thin -> Err,
    ) -> Effect[
        HttpResponseHandle[
            HTTP_AWAIT_TRAILERS if Self.has_trailers else HTTP_DONE,
            Self.has_trailers,
            True,
        ],
        Err,
        R,
    ]:
        """Close the SSE stream (`more_body=False` with empty final chunk)."""
        return self._handle^.finish_body[Err, R](construction, native_error)

    def finish_with_event[
        Err: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
    ](
        deinit self,
        construction: EffectConstruction[Err, R],
        native_error: def(AsgiError) thin -> Err,
        event: MerSseEvent,
    ) -> Effect[
        HttpResponseHandle[
            HTTP_AWAIT_TRAILERS if Self.has_trailers else HTTP_DONE,
            Self.has_trailers,
            True,
        ],
        Err,
        R,
    ]:
        """Encode and stream a final `MerSseEvent` (`more_body=False`), closing the HTTP body.
        """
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
        HttpResponseHandle[
            HTTP_AWAIT_TRAILERS if Self.has_trailers else HTTP_DONE,
            Self.has_trailers,
            True,
        ],
        Err,
        R,
    ]:
        """Encode and stream a final `SseRecord` (`more_body=False`), closing the HTTP body.
        """
        var policy = self._policy
        return self._handle^.finish_sse[Err, R](
            construction, native_error, record, policy
        )
