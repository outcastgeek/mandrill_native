"""Datastar v1 Server-Sent Events renderer (`DatastarSseRenderer`, `DatastarSignalsSseRenderer`,
renderer name `"datastar_sse"`) and linear streaming helper (`MerDatastarSseStream`) for `@mpkgs/mer`.

Delegates **100% directly** to:
- `effect_html.asgi` (`datastar_patch_elements`, `datastar_patch_signals`,
  `send_datastar_patch_elements`, `send_datastar_patch_signals`, `finish_datastar_sse`)
- `mer.http.sse` (`MerSseStream`, `SsePolicy`, `SSE_CONTENT_TYPE`, `read_sse_cursor_string`)
- `effect_server_web.json_schema` (`encode_json_with_schema_string`) for schema-typed signal JSON.

Zero hand-rolled SSE framing, zero hand-concatenated JSON, zero magic limits, zero silent clamps.
"""

from std.collections.string import StringSpan
from effect import (
    Effect,
    EffectConstruction,
    MemoryError,
    Outcome,
    PreparedMemory,
    RegionAllocation,
    RegionAllocator,
)
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from effect.schema.codec import JsonWritingCodec
from effect.schema.writer_state import JsonWriterPolicy
from asgi import (
    AsgiBytes,
    AsgiConnection,
    AsgiError,
    AsgiScope,
    HasAsgiRequest,
    HttpPhase,
    HttpResponseHandle,
    SSE_CONTENT_TYPE,
    SsePolicy,
)
from effect_html import HtmlNode
from effect_html.asgi import (
    datastar_patch_elements,
    datastar_patch_signals,
    finish_datastar_sse,
    send_datastar_patch_elements,
    send_datastar_patch_signals,
)
from ..events import MerRenderGlobals
from ..http import MerError, MerResponse, MerSseStream
from ..http.response import _mer_on_asgi
from .json import render_schema_json_string
from .registry import MerRenderer, lift_renderer_error, map_html_error_to_mer


comptime RENDERER_NAME_DATASTAR_SSE: StaticString = StaticString("datastar_sse")

# Authoritative Datastar v1 `datastar-patch-elements` merge modes.
comptime DATASTAR_MODE_OUTER: StaticString = StaticString("outer")
comptime DATASTAR_MODE_INNER: StaticString = StaticString("inner")
comptime DATASTAR_MODE_REPLACE: StaticString = StaticString("replace")
comptime DATASTAR_MODE_PREPEND: StaticString = StaticString("prepend")
comptime DATASTAR_MODE_APPEND: StaticString = StaticString("append")
comptime DATASTAR_MODE_BEFORE: StaticString = StaticString("before")
comptime DATASTAR_MODE_AFTER: StaticString = StaticString("after")
comptime DATASTAR_MODE_REMOVE: StaticString = StaticString("remove")


# ---------------------------------------------------------------------------
# 1. Typed Datastar Patch Payloads
# ---------------------------------------------------------------------------


struct DatastarElementsPatch[Node: HtmlNode](Movable):
    """Typed `datastar-patch-elements` payload carrying an `effect_html.HtmlNode`.
    """

    var node: Self.Node
    var selector: String
    var mode: String
    var event_id: String

    def __init__(
        out self,
        var node: Self.Node,
        selector: String = String(""),
        mode: String = String(DATASTAR_MODE_OUTER),
        event_id: String = String(""),
    ):
        self.node = node^
        self.selector = selector.copy()
        self.mode = mode.copy()
        self.event_id = event_id.copy()

    @staticmethod
    def from_static(
        var node: Self.Node,
        selector: StaticString = StaticString(""),
        mode: StaticString = DATASTAR_MODE_OUTER,
        event_id: StaticString = StaticString(""),
    ) -> Self:
        return Self(
            node^,
            selector=String(selector),
            mode=String(mode),
            event_id=String(event_id),
        )


struct DatastarSignalsPatch(
    Copyable, Equatable, Movable, UnsafeAuditedCapture, Writable
):
    """Typed `datastar-patch-signals` payload carrying RFC 8259 signal JSON."""

    var signals_json: String
    var only_if_missing: Bool
    var event_id: String

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        signals_json: String,
        only_if_missing: Bool = False,
        event_id: String = String(""),
    ):
        self.signals_json = signals_json.copy()
        self.only_if_missing = only_if_missing
        self.event_id = event_id.copy()

    def __init__(out self, *, copy: Self):
        self.signals_json = copy.signals_json.copy()
        self.only_if_missing = copy.only_if_missing
        self.event_id = copy.event_id.copy()

    @staticmethod
    def from_schema[
        S: JsonWritingCodec
    ](
        schema: S,
        value: S.A,
        control_memory: PreparedMemory,
        writer_policy: JsonWriterPolicy,
        only_if_missing: Bool = False,
        event_id: String = String(""),
    ) raises MerError[NoneType] -> Self:
        """Encode `value` via `effect.schema` (`render_schema_json_string`) into a `DatastarSignalsPatch`.
        """
        var encoded = render_schema_json_string(
            schema, value, control_memory, writer_policy
        )
        return Self(encoded, only_if_missing=only_if_missing, event_id=event_id)

    def __eq__(self, other: Self) -> Bool:
        return (
            self.signals_json == other.signals_json
            and self.only_if_missing == other.only_if_missing
            and self.event_id == other.event_id
        )

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "DatastarSignalsPatch(bytes=",
            self.signals_json.byte_length(),
            ", only_if_missing=",
            self.only_if_missing,
            ", event_id=",
            self.event_id,
            ")",
        )

    def write_repr_to(self, mut writer: Some[Writer]):
        self.write_to(writer)


# ---------------------------------------------------------------------------
# 2. Pure Zero-Copy Datastar v1 SSE Frame Builders (100% Delegated to `effect_html.asgi`)
# ---------------------------------------------------------------------------


def _validate_optional_sse_policy(
    policy: Optional[SsePolicy],
) raises MerError[NoneType]:
    if case .some(pol) = policy:
        try:
            _ = pol.to_c()
        except asgi_err:
            raise MerError[NoneType].from_asgi(asgi_err)


def render_datastar_patch_elements[
    Node: HtmlNode
](
    node: Node,
    selector: StringSpan,
    alloc: RegionAllocator,
    max_frame_bytes: Int,
    mode: StringSpan = StringSpan(DATASTAR_MODE_OUTER),
    event_id: StringSpan = StringSpan(""),
) raises MerError[NoneType] -> AsgiBytes:
    """Build a zero-copy `datastar-patch-elements` SSE frame directly via `effect_html.asgi.datastar_patch_elements`.
    """
    if max_frame_bytes <= 0:
        raise MerError[NoneType].config(
            String(
                "render_datastar_patch_elements max_frame_bytes must be"
                " strictly positive"
            )
        )
    try:
        return datastar_patch_elements(
            node, selector, alloc, max_frame_bytes, mode, event_id
        )
    except html_err:
        raise map_html_error_to_mer[NoneType](html_err^)


def render_datastar_patch_signals(
    signals_json: StringSpan,
    alloc: RegionAllocator,
    max_frame_bytes: Int,
    only_if_missing: Bool = False,
    event_id: StringSpan = StringSpan(""),
) raises MerError[NoneType] -> AsgiBytes:
    """Build a zero-copy `datastar-patch-signals` SSE frame directly via `effect_html.asgi.datastar_patch_signals`.
    """
    if max_frame_bytes <= 0:
        raise MerError[NoneType].config(
            String(
                "render_datastar_patch_signals max_frame_bytes must be strictly"
                " positive"
            )
        )
    try:
        return datastar_patch_signals(
            signals_json, alloc, max_frame_bytes, only_if_missing, event_id
        )
    except html_err:
        raise map_html_error_to_mer[NoneType](html_err^)


def render_datastar_patch_signals_schema[
    S: JsonWritingCodec
](
    schema: S,
    value: S.A,
    control_memory: PreparedMemory,
    alloc: RegionAllocator,
    writer_policy: JsonWriterPolicy,
    max_frame_bytes: Int,
    only_if_missing: Bool = False,
    event_id: StringSpan = StringSpan(""),
) raises MerError[NoneType] -> AsgiBytes:
    """Encode a typed `effect.schema` value and frame it as a `datastar-patch-signals` SSE chunk.
    """
    var signals_json = render_schema_json_string(
        schema, value, control_memory, writer_policy
    )
    return render_datastar_patch_signals(
        StringSpan(signals_json),
        alloc,
        max_frame_bytes,
        only_if_missing=only_if_missing,
        event_id=event_id,
    )


# ---------------------------------------------------------------------------
# 3. `MerRenderer` Implementations (`DatastarSseRenderer`, `DatastarSignalsSseRenderer`)
# ---------------------------------------------------------------------------


struct DatastarSseRenderer[Node: HtmlNode](
    Copyable, ImplicitlyCopyable, MerRenderer, Movable, UnsafeAuditedCapture
):
    """Built-in Pyramid `"datastar_sse"` renderer (`text/event-stream; charset=utf-8`)
    for `DatastarElementsPatch[Node]` values.
    """

    comptime RendererName: StaticString = RENDERER_NAME_DATASTAR_SSE
    comptime Value = DatastarElementsPatch[Self.Node]

    var policy: Optional[SsePolicy]
    var status_code: UInt16

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        policy: Optional[SsePolicy] = None,
        status_code: UInt16 = UInt16(200),
    ):
        self.policy = policy
        self.status_code = status_code

    def default_content_type(self) -> StaticString:
        return SSE_CONTENT_TYPE

    def render(
        self,
        value: Self.Value,
        globals: MerRenderGlobals,
        alloc: RegionAllocator,
        max_bytes: Int,
    ) raises MerError[NoneType] -> MerResponse:
        _ = globals
        if max_bytes <= 0:
            raise MerError[NoneType].config(
                String(
                    "DatastarSseRenderer max_bytes must be strictly positive"
                )
            )
        _validate_optional_sse_policy(self.policy)
        var frame = render_datastar_patch_elements[Self.Node](
            value.node,
            StringSpan(value.selector),
            alloc,
            max_bytes,
            mode=StringSpan(value.mode),
            event_id=StringSpan(value.event_id),
        )
        if case .some(pol) = self.policy:
            if len(frame) > pol.frame_bytes:
                var actual = len(frame)
                _ = frame^
                raise MerError[NoneType].from_memory(
                    MemoryError(
                        MemoryError.ValueTooLarge, actual, pol.frame_bytes
                    )
                )
        return MerResponse.bytes(
            frame^,
            content_type=String(SSE_CONTENT_TYPE),
            status_code=self.status_code,
        ).with_cache_control(String("no-cache"))


struct DatastarSignalsSseRenderer(
    Copyable, ImplicitlyCopyable, MerRenderer, Movable, UnsafeAuditedCapture
):
    """Built-in Pyramid `"datastar_sse"` renderer (`text/event-stream; charset=utf-8`)
    for `DatastarSignalsPatch` values.
    """

    comptime RendererName: StaticString = RENDERER_NAME_DATASTAR_SSE
    comptime Value = DatastarSignalsPatch

    var policy: Optional[SsePolicy]
    var status_code: UInt16

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        policy: Optional[SsePolicy] = None,
        status_code: UInt16 = UInt16(200),
    ):
        self.policy = policy
        self.status_code = status_code

    def default_content_type(self) -> StaticString:
        return SSE_CONTENT_TYPE

    def render(
        self,
        value: Self.Value,
        globals: MerRenderGlobals,
        alloc: RegionAllocator,
        max_bytes: Int,
    ) raises MerError[NoneType] -> MerResponse:
        _ = globals
        if max_bytes <= 0:
            raise MerError[NoneType].config(
                String(
                    "DatastarSignalsSseRenderer max_bytes must be strictly"
                    " positive"
                )
            )
        _validate_optional_sse_policy(self.policy)
        var frame = render_datastar_patch_signals(
            StringSpan(value.signals_json),
            alloc,
            max_bytes,
            only_if_missing=value.only_if_missing,
            event_id=StringSpan(value.event_id),
        )
        if case .some(pol) = self.policy:
            if len(frame) > pol.frame_bytes:
                var actual = len(frame)
                _ = frame^
                raise MerError[NoneType].from_memory(
                    MemoryError(
                        MemoryError.ValueTooLarge, actual, pol.frame_bytes
                    )
                )
        return MerResponse.bytes(
            frame^,
            content_type=String(SSE_CONTENT_TYPE),
            status_code=self.status_code,
        ).with_cache_control(String("no-cache"))


# ---------------------------------------------------------------------------
# 4. Linear `MerDatastarSseStream` (`mer.http.MerSseStream` + `effect_html.asgi`)
# ---------------------------------------------------------------------------


def _adopt_sse_stream(
    unused: Int, var stream: MerSseStream[HttpPhase.started, False]
) -> MerDatastarSseStream[HttpPhase.started]:
    _ = unused
    return MerDatastarSseStream[HttpPhase.started](stream^)


struct _DatastarContCap[C: Movable & Deinitable](Movable, UnsafeAuditedCapture):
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


def _adapt_datastar_start[
    C: Movable & Deinitable,
    B: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasAsgiRequest & Deinitable,
    cont: def(
        var C, var MerDatastarSseStream[HttpPhase.started], mut R
    ) thin -> Effect[B, MerError[E], R],
](
    var cap: C,
    var stream: MerSseStream[HttpPhase.started, False],
    mut env: R,
) -> Effect[B, MerError[E], R]:
    var ds = MerDatastarSseStream[HttpPhase.started](stream^)
    return cont(cap^, ds^, env)


def _adapt_datastar_body[
    C: Movable & Deinitable,
    B: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasAsgiRequest & Deinitable,
    cont: def(
        var C, var MerDatastarSseStream[HttpPhase.body_streaming], mut R
    ) thin -> Effect[B, MerError[E], R],
](
    var cap: _DatastarContCap[C],
    var handle: HttpResponseHandle[HttpPhase.body_streaming, False, True],
    mut env: R,
) -> Effect[B, MerError[E], R]:
    var policy, inner = cap^.into_parts()
    var ds = MerDatastarSseStream[HttpPhase.body_streaming](
        MerSseStream[HttpPhase.body_streaming, False].from_handle(
            handle^, policy
        )
    )
    return cont(inner^, ds^, env)


def _retire_datastar_done(
    unused: Int,
    var done: HttpResponseHandle[HttpPhase.complete, False, True],
) -> MerResponse:
    _ = unused
    _ = done^
    return MerResponse.already_committed()


struct MerDatastarSseStream[phase: Int = HttpPhase.started](
    Movable,
    UnsafeAuditedCapture,
    Deinitable where phase == HttpPhase.complete else (
        "MerDatastarSseStream is linear and must be finished via finish() or"
        " abort() before leaving scope"
    ),
):
    """Conditional linear Datastar v1 SSE stream composing `MerSseStream` + `SsePolicy`
    with `effect_html.asgi` zero-copy Datastar patch senders.
    """

    var _stream: MerSseStream[Self.phase, False]

    @staticmethod
    @inline(.always)
    def audit_capture():
        MerSseStream[Self.phase, False].audit_capture()

    def __init__(out self, var stream: MerSseStream[Self.phase, False]):
        self._stream = stream^

    @staticmethod
    def from_sse_stream(var stream: MerSseStream[Self.phase, False]) -> Self:
        return Self(stream^)

    def abort(deinit self):
        """Explicitly discard an unfinished Datastar SSE stream on an unrecoverable error path."""
        self._stream^.abort()

    @staticmethod
    def start[
        C: Movable & Deinitable,
        B: Movable & Deinitable,
        E: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
        cont: def(
            var C, var MerDatastarSseStream[HttpPhase.started], mut R
        ) thin -> Effect[B, MerError[E], R],
    ](
        var handle: HttpResponseHandle[HttpPhase.unstarted, False, True],
        construction: EffectConstruction[MerError[E], R],
        policy: SsePolicy,
        var capture: C,
    ) -> Effect[B, MerError[E], R]:
        """Validate `policy` and commit `200 text/event-stream; charset=utf-8` + `cache-control: no-cache`."""
        try:
            _ = policy.to_c()
        except asgi_err:
            handle^.abort()
            _ = capture^
            return Effect[B, MerError[E], R].from_result_once_with_storage(
                construction,
                Outcome[B, MerError[E]].failure(MerError[E].from_asgi(asgi_err)),
            )
        return MerSseStream[HttpPhase.started, False].start[
            C,
            B,
            MerError[E],
            R,
            _adapt_datastar_start[C, B, E, R, cont],
        ](handle^, construction, _mer_on_asgi[E], policy, capture^)

    @staticmethod
    def begin[
        C: Movable & Deinitable,
        B: Movable & Deinitable,
        E: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
        cont: def(
            var C, var MerDatastarSseStream[HttpPhase.started], mut R
        ) thin -> Effect[B, MerError[E], R],
    ](
        conn: AsgiConnection,
        construction: EffectConstruction[MerError[E], R],
        policy: SsePolicy,
        var capture: C,
    ) -> Effect[B, MerError[E], R]:
        """Begin a Datastar v1 SSE stream directly from a bound `AsgiConnection`."""
        return Self.start[C, B, E, R, cont](
            HttpResponseHandle[HttpPhase.unstarted, False, True].begin(conn),
            construction,
            policy,
            capture^,
        )

    def policy(self) -> SsePolicy:
        return self._stream.policy()

    def into_sse_stream(deinit self) -> MerSseStream[Self.phase, False]:
        return self._stream^

    def read_cursor(
        self, scope: AsgiScope, alloc: RegionAllocator
    ) raises AsgiError -> Optional[RegionAllocation]:
        return self._stream.read_cursor(scope, alloc)

    def read_cursor_string(
        self, scope: AsgiScope, alloc: RegionAllocator
    ) raises AsgiError -> Optional[String]:
        return self._stream.read_cursor_string(scope, alloc)

    def patch_elements[
        Node: HtmlNode,
        C: Movable & Deinitable,
        B: Movable & Deinitable,
        E: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
        cont: def(
            var C, var MerDatastarSseStream[HttpPhase.body_streaming], mut R
        ) thin -> Effect[B, MerError[E], R],
    ](
        deinit self,
        construction: EffectConstruction[MerError[E], R],
        node: Node,
        selector: StringSpan,
        alloc: RegionAllocator,
        var capture: C,
        mode: StringSpan = StringSpan(DATASTAR_MODE_OUTER),
        event_id: StringSpan = StringSpan(""),
    ) -> Effect[B, MerError[E], R] where (
        Self.phase == HttpPhase.started or Self.phase == HttpPhase.body_streaming
    ):
        """Render and stream a `datastar-patch-elements` chunk bounded by `self.policy().frame_bytes`."""
        var stream = self._stream^
        var pol = stream.policy()
        try:
            _ = pol.to_c()
        except asgi_err:
            stream^.abort()
            _ = capture^
            return Effect[B, MerError[E], R].from_result_once_with_storage(
                construction,
                Outcome[B, MerError[E]].failure(MerError[E].from_asgi(asgi_err)),
            )
        var handle = stream^.into_handle()
        try:
            return send_datastar_patch_elements[
                Node,
                _DatastarContCap[C],
                B,
                MerError[E],
                R,
                _adapt_datastar_body[C, B, E, R, cont],
            ](
                handle^,
                construction,
                _mer_on_asgi[E],
                node,
                selector,
                alloc,
                pol.frame_bytes,
                _DatastarContCap[C](pol, capture^),
                mode,
                event_id,
            )
        except html_err:
            return Effect[B, MerError[E], R].from_result_once_with_storage(
                construction,
                Outcome[B, MerError[E]].failure(
                    map_html_error_to_mer[E](html_err^)
                ),
            )

    def patch_signals[
        C: Movable & Deinitable,
        B: Movable & Deinitable,
        E: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
        cont: def(
            var C, var MerDatastarSseStream[HttpPhase.body_streaming], mut R
        ) thin -> Effect[B, MerError[E], R],
    ](
        deinit self,
        construction: EffectConstruction[MerError[E], R],
        signals_json: StringSpan,
        alloc: RegionAllocator,
        var capture: C,
        only_if_missing: Bool = False,
        event_id: StringSpan = StringSpan(""),
    ) -> Effect[B, MerError[E], R] where (
        Self.phase == HttpPhase.started or Self.phase == HttpPhase.body_streaming
    ):
        """Build and stream a `datastar-patch-signals` chunk bounded by `self.policy().frame_bytes`."""
        var stream = self._stream^
        var pol = stream.policy()
        try:
            _ = pol.to_c()
        except asgi_err:
            stream^.abort()
            _ = capture^
            return Effect[B, MerError[E], R].from_result_once_with_storage(
                construction,
                Outcome[B, MerError[E]].failure(MerError[E].from_asgi(asgi_err)),
            )
        var handle = stream^.into_handle()
        try:
            return send_datastar_patch_signals[
                _DatastarContCap[C],
                B,
                MerError[E],
                R,
                _adapt_datastar_body[C, B, E, R, cont],
            ](
                handle^,
                construction,
                _mer_on_asgi[E],
                signals_json,
                alloc,
                pol.frame_bytes,
                _DatastarContCap[C](pol, capture^),
                only_if_missing,
                event_id,
            )
        except html_err:
            return Effect[B, MerError[E], R].from_result_once_with_storage(
                construction,
                Outcome[B, MerError[E]].failure(
                    map_html_error_to_mer[E](html_err^)
                ),
            )

    def patch_signals_schema[
        S: JsonWritingCodec,
        C: Movable & Deinitable,
        B: Movable & Deinitable,
        E: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
        cont: def(
            var C, var MerDatastarSseStream[HttpPhase.body_streaming], mut R
        ) thin -> Effect[B, MerError[E], R],
    ](
        deinit self,
        construction: EffectConstruction[MerError[E], R],
        schema: S,
        value: S.A,
        control_memory: PreparedMemory,
        alloc: RegionAllocator,
        writer_policy: JsonWriterPolicy,
        var capture: C,
        only_if_missing: Bool = False,
        event_id: StringSpan = StringSpan(""),
    ) -> Effect[B, MerError[E], R] where (
        Self.phase == HttpPhase.started or Self.phase == HttpPhase.body_streaming
    ):
        """Encode `value` via `effect.schema` and stream it as a `datastar-patch-signals` chunk."""
        var signals_json: String
        try:
            signals_json = render_schema_json_string(
                schema, value, control_memory, writer_policy
            )
        except mer_err:
            self^.abort()
            _ = capture^
            return Effect[B, MerError[E], R].from_result_once_with_storage(
                construction,
                Outcome[B, MerError[E]].failure(
                    lift_renderer_error[E](mer_err^)
                ),
            )
        return self^.patch_signals[C, B, E, R, cont](
            construction,
            StringSpan(signals_json),
            alloc,
            capture^,
            only_if_missing=only_if_missing,
            event_id=event_id,
        )

    def finish[
        E: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
    ](
        deinit self,
        construction: EffectConstruction[MerError[E], R],
        var final_frame: AsgiBytes = AsgiBytes.empty(),
    ) -> Effect[MerResponse, MerError[E], R] where (
        Self.phase == HttpPhase.started or Self.phase == HttpPhase.body_streaming
    ):
        """Close the Datastar SSE stream (`more_body=False`) and return `MerResponse.already_committed()`."""
        var handle = self._stream^.into_handle()
        return finish_datastar_sse[MerError[E], R](
            handle^, construction, _mer_on_asgi[E], final_frame^
        ).map_with_storage[Int, MerResponse, _retire_datastar_done](
            construction, 0
        )
