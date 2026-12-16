"""Zero-vtable `comptime` callable binding traits & zero-sized adapters for `@mpkgs/mer`
(`mer.views.bindings`).

Replaces phantom marker structs with real Mojo function bindings stored inside
`MerActionSpec.TargetType` and dispatched at `comptime` via `conforms_to(...)`:
- Views: `MerSyncCallableView`, `MerEffectCallableView`, `SyncReadView`, `SyncMutView`,
  `SyncReadStringView`, `SyncMutStringView`, `SyncRaisingView`, `EffectView`,
  `SyncReadHtmlView`, `SyncMutHtmlView`, `SyncRaisingHtmlView`, `EffectHtmlView`,
  `SyncReadJsonWritableView`, `SyncMutJsonWritableView`, `SyncRaisingJsonWritableView`,
  `EffectJsonWritableView`, `RenderedSyncView`.
- Tweens: `MerCallableTween`, `TweenBinding`.
- Exception / NotFound / Forbidden views: `MerCallableExceptionView`,
  `MerSyncCallableExceptionView`, `EffectExceptionView`, `EffectErrExceptionView`,
  `EffectHandlerExceptionView`, `SyncExceptionView`, `SyncMutExceptionView`,
  `SyncHtmlExceptionView`, `SyncMutHtmlExceptionView`, `SyncJsonWritableExceptionView`,
  `SyncMutJsonWritableExceptionView`.
- Subscribers: `MerBeforeRenderCallable`, `BeforeRenderBinding`.
- WebSocket views: `MerCallableWsView`, `WsViewBinding`.
- Static asset & locale bundle auto-dispatch sources: `MerStaticAssetSource`,
  `MerLocaleBundleSource`.

All traits follow Mojo 1.3's associated `comptime` type convention (`Env`, `Err`)
with zero vtables, zero heap closures, zero magic numbers, and zero silent clamps.
"""

from std.builtin.rebind import rebind
from effect import (
    Effect,
    EffectConstruction,
    HasMemory,
    Outcome,
    PreparedMemory,
    RegionAllocator,
)
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from asgi import (
    AsgiScope,
    HasAsgiPayloadMemory,
    HasAsgiRequest,
    WS_CONNECTING,
)
from effect_html import HtmlNode
from ..events import BeforeRenderEvent, MerSubscriberRegistry
from ..http import (
    HttpError,
    MerError,
    MerJsonWritable,
    MerRequest,
    MerResponse,
    MerResponseDraft,
)
from ..http.response import _mer_on_memory
from ..renderers import (
    HtmlRenderer,
    JsonWritableRenderer,
    MerRenderContext,
    MerRenderer,
    ProblemJsonRenderer,
    StringRenderer,
    active_renderer_name,
    lift_renderer_error,
    render_to_response_effect,
)
from .compose import MerHandler
from .websocket import MerWebSocketSession, MerWsHandler


# ---------------------------------------------------------------------------
# 1. Callable View Traits & Zero-Sized Adapters
# ---------------------------------------------------------------------------


trait MerSyncCallableView:
    """Zero-vtable `comptime` trait for synchronous views bound into `Configurator`.
    """

    comptime Env: HasMemory & Deinitable

    @staticmethod
    def invoke_sync[
        E: Movable & Deinitable
    ](
        mut req: MerRequest[Self.Env],
        max_render_bytes: Int,
        subs: MerSubscriberRegistry[Self.Env],
    ) -> Effect[MerResponse, MerError[E], Self.Env]:
        ...


trait MerEffectCallableView:
    """Zero-vtable `comptime` trait for effectful (or raising) views bound into `Configurator`.
    """

    comptime Err: Movable & Deinitable
    comptime Env: HasMemory & Deinitable

    @staticmethod
    def invoke_effect(
        mut req: MerRequest[Self.Env],
        max_render_bytes: Int,
        subs: MerSubscriberRegistry[Self.Env],
    ) -> Effect[MerResponse, MerError[Self.Err], Self.Env]:
        ...


struct SyncReadView[
    R: HasMemory & Deinitable,
    F: def(MerRequest[R]) thin -> MerResponse,
](Copyable, ImplicitlyCopyable, MerSyncCallableView, Movable):
    """Zero-sized adapter binding a read-only sync `def(MerRequest[R]) -> MerResponse` view.
    """

    comptime Env = Self.R

    def __init__(out self):
        pass

    @staticmethod
    def invoke_sync[
        E: Movable & Deinitable
    ](
        mut req: MerRequest[Self.Env],
        max_render_bytes: Int,
        subs: MerSubscriberRegistry[Self.Env],
    ) -> Effect[MerResponse, MerError[E], Self.Env]:
        _ = max_render_bytes
        _ = subs
        var resp = Self.F(req)
        return req.succeed[MerResponse, E](resp^)


struct SyncMutView[
    R: HasMemory & Deinitable,
    F: def(mut MerRequest[R]) thin -> MerResponse,
](Copyable, ImplicitlyCopyable, MerSyncCallableView, Movable):
    """Zero-sized adapter binding a mutable sync `def(mut MerRequest[R]) -> MerResponse` view.
    """

    comptime Env = Self.R

    def __init__(out self):
        pass

    @staticmethod
    def invoke_sync[
        E: Movable & Deinitable
    ](
        mut req: MerRequest[Self.Env],
        max_render_bytes: Int,
        subs: MerSubscriberRegistry[Self.Env],
    ) -> Effect[MerResponse, MerError[E], Self.Env]:
        _ = max_render_bytes
        _ = subs
        var resp = Self.F(req)
        return req.succeed[MerResponse, E](resp^)


struct SyncReadStringView[
    R: HasMemory & Deinitable,
    F: def(MerRequest[R]) thin -> String,
](Copyable, ImplicitlyCopyable, MerSyncCallableView, Movable):
    """Zero-sized adapter binding a read-only sync `def(MerRequest[R]) -> String` view
    rendered through `StringRenderer` + `render_to_response_effect` (firing `BeforeRender`).
    """

    comptime Env = Self.R

    def __init__(out self):
        pass

    @staticmethod
    def invoke_sync[
        E: Movable & Deinitable
    ](
        mut req: MerRequest[Self.Env],
        max_render_bytes: Int,
        subs: MerSubscriberRegistry[Self.Env],
    ) -> Effect[MerResponse, MerError[E], Self.Env]:
        var value = Self.F(req)
        return render_to_response_effect[StringRenderer, E, Self.Env](
            StringRenderer(), value, req, subs, max_render_bytes
        )


struct SyncMutStringView[
    R: HasMemory & Deinitable,
    F: def(mut MerRequest[R]) thin -> String,
](Copyable, ImplicitlyCopyable, MerSyncCallableView, Movable):
    """Zero-sized adapter binding a mutable sync `def(mut MerRequest[R]) -> String` view
    rendered through `StringRenderer` + `render_to_response_effect` (firing `BeforeRender`).
    """

    comptime Env = Self.R

    def __init__(out self):
        pass

    @staticmethod
    def invoke_sync[
        E: Movable & Deinitable
    ](
        mut req: MerRequest[Self.Env],
        max_render_bytes: Int,
        subs: MerSubscriberRegistry[Self.Env],
    ) -> Effect[MerResponse, MerError[E], Self.Env]:
        var value = Self.F(req)
        return render_to_response_effect[StringRenderer, E, Self.Env](
            StringRenderer(), value, req, subs, max_render_bytes
        )


struct SyncRaisingView[
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    F: def(mut MerRequest[R]) thin raises MerError[E] -> MerResponse,
](Copyable, ImplicitlyCopyable, MerEffectCallableView, Movable):
    """Zero-sized adapter binding a raising sync `def(mut MerRequest[R]) raises MerError[E] -> MerResponse` view.
    """

    comptime Err = Self.E
    comptime Env = Self.R

    def __init__(out self):
        pass

    @staticmethod
    def invoke_effect(
        mut req: MerRequest[Self.Env],
        max_render_bytes: Int,
        subs: MerSubscriberRegistry[Self.Env],
    ) -> Effect[MerResponse, MerError[Self.Err], Self.Env]:
        _ = max_render_bytes
        _ = subs
        try:
            var resp = Self.F(req)
            return req.succeed[MerResponse, Self.Err](resp^)
        except err:
            return req.fail[MerResponse, Self.Err](err^)


struct EffectView[
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    F: MerHandler[E, R],
](Copyable, ImplicitlyCopyable, MerEffectCallableView, Movable):
    """Zero-sized adapter binding a full effectful `MerHandler[E, R]` view."""

    comptime Err = Self.E
    comptime Env = Self.R

    def __init__(out self):
        pass

    @staticmethod
    def invoke_effect(
        mut req: MerRequest[Self.Env],
        max_render_bytes: Int,
        subs: MerSubscriberRegistry[Self.Env],
    ) -> Effect[MerResponse, MerError[Self.Err], Self.Env]:
        _ = max_render_bytes
        _ = subs
        return Self.F(req)


# ---------------------------------------------------------------------------
# 1b. Owned Effect-Rendering Capture & Direct `HtmlNode` / `MerJsonWritable` Views
# ---------------------------------------------------------------------------


struct _EffectRenderCapture[R: HasMemory & Deinitable](
    Movable, UnsafeAuditedCapture
):
    """Owned capture carried into `flat_map_once_with_storage` to render an
    asynchronously produced `HtmlNode` or `MerJsonWritable` into a `MerResponse`,
    firing `BeforeRender` subscribers and merging staged `req.response` metadata.
    """

    var construction: PreparedMemory
    var payload_alloc: RegionAllocator
    var subs: MerSubscriberRegistry[Self.R]
    var render_ctx: MerRenderContext
    var draft: MerResponseDraft
    var max_render_bytes: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[PreparedMemory]()
        require_owned_capture[RegionAllocator]()
        MerSubscriberRegistry[Self.R].audit_capture()
        MerRenderContext.audit_capture()
        MerResponseDraft.audit_capture()

    def __init__(
        out self,
        var construction: PreparedMemory,
        var payload_alloc: RegionAllocator,
        var subs: MerSubscriberRegistry[Self.R],
        var render_ctx: MerRenderContext,
        var draft: MerResponseDraft,
        max_render_bytes: Int,
    ):
        self.construction = construction^
        self.payload_alloc = payload_alloc^
        self.subs = subs^
        self.render_ctx = render_ctx^
        self.draft = draft^
        self.max_render_bytes = max_render_bytes


def _render_effect_html[
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    Node: HtmlNode,
](
    var cap: _EffectRenderCapture[R],
    var node: Node,
    mut env: R,
) -> Effect[
    MerResponse, MerError[E], R
]:
    _ = env
    var c: EffectConstruction[MerError[E], R]
    try:
        c = EffectConstruction[MerError[E], R](
            cap.construction.try_clone(), _mer_on_memory[E]
        )
    except mem_err:
        _ = node^
        _ = cap^
        return Effect[MerResponse, MerError[E], R].refused(
            mem_err^, _mer_on_memory[E]
        )
    if cap.max_render_bytes <= 0:
        _ = node^
        _ = cap^
        return Effect[
            MerResponse, MerError[E], R
        ].from_result_once_with_storage(
            c,
            Outcome[MerResponse, MerError[E]].failure(
                MerError[E].config(
                    String(
                        "EffectHtmlView max_render_bytes must be strictly"
                        " positive"
                    )
                )
            ),
        )
    var ev = cap.render_ctx.to_before_render_event()
    cap.subs.notify_before_render(ev)
    try:
        var resp = HtmlRenderer[Node]().render(
            node, ev.globals, cap.payload_alloc, cap.max_render_bytes
        )
        var merged = resp^.merge_draft(cap.draft)
        _ = node^
        _ = cap^
        return Effect[
            MerResponse, MerError[E], R
        ].from_result_once_with_storage(
            c, Outcome[MerResponse, MerError[E]].success(merged^)
        )
    except err:
        _ = node^
        _ = cap^
        return Effect[
            MerResponse, MerError[E], R
        ].from_result_once_with_storage(
            c,
            Outcome[MerResponse, MerError[E]].failure(
                lift_renderer_error[E](err^)
            ),
        )


def _render_effect_json_writable[
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    T: MerJsonWritable,
](
    var cap: _EffectRenderCapture[R],
    var value: T,
    mut env: R,
) -> Effect[
    MerResponse, MerError[E], R
]:
    _ = env
    var c: EffectConstruction[MerError[E], R]
    try:
        c = EffectConstruction[MerError[E], R](
            cap.construction.try_clone(), _mer_on_memory[E]
        )
    except mem_err:
        _ = value^
        _ = cap^
        return Effect[MerResponse, MerError[E], R].refused(
            mem_err^, _mer_on_memory[E]
        )
    if cap.max_render_bytes <= 0:
        _ = value^
        _ = cap^
        return Effect[
            MerResponse, MerError[E], R
        ].from_result_once_with_storage(
            c,
            Outcome[MerResponse, MerError[E]].failure(
                MerError[E].config(
                    String(
                        "EffectJsonWritableView max_render_bytes must be"
                        " strictly positive"
                    )
                )
            ),
        )
    var ev = cap.render_ctx.to_before_render_event()
    cap.subs.notify_before_render(ev)
    try:
        var resp = JsonWritableRenderer[T]().render(
            value, ev.globals, cap.payload_alloc, cap.max_render_bytes
        )
        var merged = resp^.merge_draft(cap.draft)
        _ = value^
        _ = cap^
        return Effect[
            MerResponse, MerError[E], R
        ].from_result_once_with_storage(
            c, Outcome[MerResponse, MerError[E]].success(merged^)
        )
    except err:
        _ = value^
        _ = cap^
        return Effect[
            MerResponse, MerError[E], R
        ].from_result_once_with_storage(
            c,
            Outcome[MerResponse, MerError[E]].failure(
                lift_renderer_error[E](err^)
            ),
        )


struct SyncReadHtmlView[
    R: HasMemory & Deinitable,
    Node: HtmlNode,
    F: def(MerRequest[R]) thin -> Node,
](Copyable, ImplicitlyCopyable, MerSyncCallableView, Movable):
    """Zero-sized adapter binding a read-only sync `def(MerRequest[R]) -> Node` view
    rendered through `HtmlRenderer[Node]` + `render_to_response_effect` (firing `BeforeRender`).
    """

    comptime Env = Self.R

    def __init__(out self):
        pass

    @staticmethod
    def invoke_sync[
        E: Movable & Deinitable
    ](
        mut req: MerRequest[Self.Env],
        max_render_bytes: Int,
        subs: MerSubscriberRegistry[Self.Env],
    ) -> Effect[MerResponse, MerError[E], Self.Env]:
        var node = Self.F(req)
        var ctx_kind = req.context_type_name.copy()
        return render_to_response_effect[HtmlRenderer[Self.Node], E, Self.Env](
            HtmlRenderer[Self.Node](),
            node,
            req,
            subs,
            max_render_bytes,
            ctx_kind,
        )


struct SyncMutHtmlView[
    R: HasMemory & Deinitable,
    Node: HtmlNode,
    F: def(mut MerRequest[R]) thin -> Node,
](Copyable, ImplicitlyCopyable, MerSyncCallableView, Movable):
    """Zero-sized adapter binding a mutable sync `def(mut MerRequest[R]) -> Node` view
    rendered through `HtmlRenderer[Node]` + `render_to_response_effect` (firing `BeforeRender`).
    """

    comptime Env = Self.R

    def __init__(out self):
        pass

    @staticmethod
    def invoke_sync[
        E: Movable & Deinitable
    ](
        mut req: MerRequest[Self.Env],
        max_render_bytes: Int,
        subs: MerSubscriberRegistry[Self.Env],
    ) -> Effect[MerResponse, MerError[E], Self.Env]:
        var node = Self.F(req)
        var ctx_kind = req.context_type_name.copy()
        return render_to_response_effect[HtmlRenderer[Self.Node], E, Self.Env](
            HtmlRenderer[Self.Node](),
            node,
            req,
            subs,
            max_render_bytes,
            ctx_kind,
        )


struct SyncRaisingHtmlView[
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    Node: HtmlNode,
    F: def(mut MerRequest[R]) thin raises MerError[E] -> Node,
](Copyable, ImplicitlyCopyable, MerEffectCallableView, Movable):
    """Zero-sized adapter binding a raising sync `def(mut MerRequest[R]) raises MerError[E] -> Node`
    view rendered through `HtmlRenderer[Node]` + `render_to_response_effect` (firing `BeforeRender`).
    """

    comptime Err = Self.E
    comptime Env = Self.R

    def __init__(out self):
        pass

    @staticmethod
    def invoke_effect(
        mut req: MerRequest[Self.Env],
        max_render_bytes: Int,
        subs: MerSubscriberRegistry[Self.Env],
    ) -> Effect[MerResponse, MerError[Self.Err], Self.Env]:
        try:
            var node = Self.F(req)
            var ctx_kind = req.context_type_name.copy()
            return render_to_response_effect[
                HtmlRenderer[Self.Node], Self.Err, Self.Env
            ](
                HtmlRenderer[Self.Node](),
                node,
                req,
                subs,
                max_render_bytes,
                ctx_kind,
            )
        except err:
            return req.fail[MerResponse, Self.Err](err^)


struct EffectHtmlView[
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    Node: HtmlNode,
    F: def(mut MerRequest[R]) thin -> Effect[Node, MerError[E], R],
](Copyable, ImplicitlyCopyable, MerEffectCallableView, Movable):
    """Zero-sized adapter binding an effectful `def(mut MerRequest[R]) -> Effect[Node, MerError[E], R]`
    view rendered through `HtmlRenderer[Node]` via `flat_map_once_with_storage` (auto-firing
    `BeforeRender` and merging staged `req.response` metadata inside consumer `R` memory).
    """

    comptime Err = Self.E
    comptime Env = Self.R

    def __init__(out self):
        pass

    @staticmethod
    def invoke_effect(
        mut req: MerRequest[Self.Env],
        max_render_bytes: Int,
        subs: MerSubscriberRegistry[Self.Env],
    ) -> Effect[MerResponse, MerError[Self.Err], Self.Env]:
        var eff = Self.F(req)
        var c: EffectConstruction[MerError[Self.Err], Self.Env]
        var c_mem: PreparedMemory
        var p_alloc: RegionAllocator
        try:
            c = req.effect_construction[Self.Err]()
            c_mem = req.construction_memory().try_clone()
            p_alloc = req.payload_allocator().try_clone()
        except mem_err:
            _ = eff^
            return Effect[MerResponse, MerError[Self.Err], Self.Env].refused(
                mem_err^, _mer_on_memory[Self.Err]
            )
        var active_name = active_renderer_name[
            HtmlRenderer[Self.Node], Self.Env
        ](req)
        var render_ctx = MerRenderContext.from_request(
            req, active_name, max_render_bytes, req.context_type_name
        )
        var cap = _EffectRenderCapture[Self.Env](
            c_mem^,
            p_alloc^,
            subs.copy(),
            render_ctx^,
            req.response.copy(),
            max_render_bytes,
        )
        return eff^.flat_map_once_with_storage[
            _EffectRenderCapture[Self.Env],
            MerResponse,
            _render_effect_html[Self.Err, Self.Env, Self.Node],
        ](c, cap^)


struct SyncReadJsonWritableView[
    R: HasMemory & Deinitable,
    T: MerJsonWritable,
    F: def(MerRequest[R]) thin -> T,
](Copyable, ImplicitlyCopyable, MerSyncCallableView, Movable):
    """Zero-sized adapter binding a read-only sync `def(MerRequest[R]) -> T` view
    rendered through `JsonWritableRenderer[T]` + `render_to_response_effect` (firing `BeforeRender`).
    """

    comptime Env = Self.R

    def __init__(out self):
        pass

    @staticmethod
    def invoke_sync[
        E: Movable & Deinitable
    ](
        mut req: MerRequest[Self.Env],
        max_render_bytes: Int,
        subs: MerSubscriberRegistry[Self.Env],
    ) -> Effect[MerResponse, MerError[E], Self.Env]:
        var value = Self.F(req)
        var ctx_kind = req.context_type_name.copy()
        return render_to_response_effect[
            JsonWritableRenderer[Self.T], E, Self.Env
        ](
            JsonWritableRenderer[Self.T](),
            value,
            req,
            subs,
            max_render_bytes,
            ctx_kind,
        )


struct SyncMutJsonWritableView[
    R: HasMemory & Deinitable,
    T: MerJsonWritable,
    F: def(mut MerRequest[R]) thin -> T,
](Copyable, ImplicitlyCopyable, MerSyncCallableView, Movable):
    """Zero-sized adapter binding a mutable sync `def(mut MerRequest[R]) -> T` view
    rendered through `JsonWritableRenderer[T]` + `render_to_response_effect` (firing `BeforeRender`).
    """

    comptime Env = Self.R

    def __init__(out self):
        pass

    @staticmethod
    def invoke_sync[
        E: Movable & Deinitable
    ](
        mut req: MerRequest[Self.Env],
        max_render_bytes: Int,
        subs: MerSubscriberRegistry[Self.Env],
    ) -> Effect[MerResponse, MerError[E], Self.Env]:
        var value = Self.F(req)
        var ctx_kind = req.context_type_name.copy()
        return render_to_response_effect[
            JsonWritableRenderer[Self.T], E, Self.Env
        ](
            JsonWritableRenderer[Self.T](),
            value,
            req,
            subs,
            max_render_bytes,
            ctx_kind,
        )


struct SyncRaisingJsonWritableView[
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    T: MerJsonWritable,
    F: def(mut MerRequest[R]) thin raises MerError[E] -> T,
](Copyable, ImplicitlyCopyable, MerEffectCallableView, Movable):
    """Zero-sized adapter binding a raising sync `def(mut MerRequest[R]) raises MerError[E] -> T`
    view rendered through `JsonWritableRenderer[T]` + `render_to_response_effect` (firing `BeforeRender`).
    """

    comptime Err = Self.E
    comptime Env = Self.R

    def __init__(out self):
        pass

    @staticmethod
    def invoke_effect(
        mut req: MerRequest[Self.Env],
        max_render_bytes: Int,
        subs: MerSubscriberRegistry[Self.Env],
    ) -> Effect[MerResponse, MerError[Self.Err], Self.Env]:
        try:
            var value = Self.F(req)
            var ctx_kind = req.context_type_name.copy()
            return render_to_response_effect[
                JsonWritableRenderer[Self.T], Self.Err, Self.Env
            ](
                JsonWritableRenderer[Self.T](),
                value,
                req,
                subs,
                max_render_bytes,
                ctx_kind,
            )
        except err:
            return req.fail[MerResponse, Self.Err](err^)


struct EffectJsonWritableView[
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    T: MerJsonWritable,
    F: def(mut MerRequest[R]) thin -> Effect[T, MerError[E], R],
](Copyable, ImplicitlyCopyable, MerEffectCallableView, Movable):
    """Zero-sized adapter binding an effectful `def(mut MerRequest[R]) -> Effect[T, MerError[E], R]`
    view rendered through `JsonWritableRenderer[T]` via `flat_map_once_with_storage` (auto-firing
    `BeforeRender` and merging staged `req.response` metadata inside consumer `R` memory).
    """

    comptime Err = Self.E
    comptime Env = Self.R

    def __init__(out self):
        pass

    @staticmethod
    def invoke_effect(
        mut req: MerRequest[Self.Env],
        max_render_bytes: Int,
        subs: MerSubscriberRegistry[Self.Env],
    ) -> Effect[MerResponse, MerError[Self.Err], Self.Env]:
        var eff = Self.F(req)
        var c: EffectConstruction[MerError[Self.Err], Self.Env]
        var c_mem: PreparedMemory
        var p_alloc: RegionAllocator
        try:
            c = req.effect_construction[Self.Err]()
            c_mem = req.construction_memory().try_clone()
            p_alloc = req.payload_allocator().try_clone()
        except mem_err:
            _ = eff^
            return Effect[MerResponse, MerError[Self.Err], Self.Env].refused(
                mem_err^, _mer_on_memory[Self.Err]
            )
        var active_name = active_renderer_name[
            JsonWritableRenderer[Self.T], Self.Env
        ](req)
        var render_ctx = MerRenderContext.from_request(
            req, active_name, max_render_bytes, req.context_type_name
        )
        var cap = _EffectRenderCapture[Self.Env](
            c_mem^,
            p_alloc^,
            subs.copy(),
            render_ctx^,
            req.response.copy(),
            max_render_bytes,
        )
        return eff^.flat_map_once_with_storage[
            _EffectRenderCapture[Self.Env],
            MerResponse,
            _render_effect_json_writable[Self.Err, Self.Env, Self.T],
        ](c, cap^)


struct RenderedSyncView[
    R: HasMemory & Deinitable,
    T: Movable & Deinitable,
    Renderer: MerRenderer,
    F: def(mut MerRequest[R]) thin -> T,
](Copyable, ImplicitlyCopyable, MerSyncCallableView, Movable):
    """Zero-sized adapter binding a sync `def(mut MerRequest[R]) -> T` view rendered via
    `Renderer` (`StringRenderer`, `ProblemJsonRenderer`, `HtmlRenderer[T]`, or any
    `Defaultable` `MerRenderer` whose `Value == T`) + `render_to_response_effect`.
    """

    comptime Env = Self.R

    def __init__(out self):
        pass

    @staticmethod
    def invoke_sync[
        E: Movable & Deinitable
    ](
        mut req: MerRequest[Self.Env],
        max_render_bytes: Int,
        subs: MerSubscriberRegistry[Self.Env],
    ) -> Effect[MerResponse, MerError[E], Self.Env]:
        comptime assert (
            Self.Renderer.Value == Self.T
        ), "RenderedSyncView: Renderer.Value must match handler return type T"
        var value = Self.F(req)
        comptime Rend = Self.Renderer
        comptime ValT = Self.T
        comptime if Rend == StringRenderer:
            var renderer = StringRenderer()
            return render_to_response_effect[StringRenderer, E, Self.Env](
                renderer,
                rebind[String](value),
                req,
                subs,
                max_render_bytes,
            )
        elif Rend == ProblemJsonRenderer:
            var renderer = ProblemJsonRenderer()
            return render_to_response_effect[ProblemJsonRenderer, E, Self.Env](
                renderer,
                rebind[HttpError](value),
                req,
                subs,
                max_render_bytes,
            )
        elif conforms_to(Rend, Defaultable):
            var renderer = Rend()
            return render_to_response_effect[Rend, E, Self.Env](
                renderer,
                rebind[Rend.Value](value),
                req,
                subs,
                max_render_bytes,
            )
        else:
            comptime if conforms_to(ValT, HtmlNode):
                comptime if Rend == HtmlRenderer[ValT]:
                    var renderer = HtmlRenderer[ValT]()
                    return render_to_response_effect[
                        HtmlRenderer[ValT], E, Self.Env
                    ](
                        renderer,
                        rebind[ValT](value),
                        req,
                        subs,
                        max_render_bytes,
                    )
                elif conforms_to(ValT, MerJsonWritable):
                    comptime if Rend == JsonWritableRenderer[ValT]:
                        var renderer = JsonWritableRenderer[ValT]()
                        return render_to_response_effect[
                            JsonWritableRenderer[ValT], E, Self.Env
                        ](
                            renderer,
                            rebind[ValT](value),
                            req,
                            subs,
                            max_render_bytes,
                        )
                    else:
                        comptime assert False, (
                            "RenderedSyncView: Renderer must conform to"
                            " Defaultable (or be StringRenderer,"
                            " ProblemJsonRenderer, HtmlRenderer, or"
                            " JsonWritableRenderer)"
                        )
                else:
                    comptime assert False, (
                        "RenderedSyncView: Renderer must conform to"
                        " Defaultable (or be StringRenderer,"
                        " ProblemJsonRenderer, HtmlRenderer, or"
                        " JsonWritableRenderer)"
                    )
            elif conforms_to(ValT, MerJsonWritable):
                comptime if Rend == JsonWritableRenderer[ValT]:
                    var renderer = JsonWritableRenderer[ValT]()
                    return render_to_response_effect[
                        JsonWritableRenderer[ValT], E, Self.Env
                    ](
                        renderer,
                        rebind[ValT](value),
                        req,
                        subs,
                        max_render_bytes,
                    )
                else:
                    comptime assert False, (
                        "RenderedSyncView: Renderer must conform to"
                        " Defaultable (or be StringRenderer,"
                        " ProblemJsonRenderer, HtmlRenderer, or"
                        " JsonWritableRenderer)"
                    )
            else:
                comptime assert False, (
                    "RenderedSyncView: Renderer must conform to Defaultable"
                    " (or be StringRenderer, ProblemJsonRenderer,"
                    " HtmlRenderer, or JsonWritableRenderer)"
                )


# ---------------------------------------------------------------------------
# 2. Callable Tween Trait & Zero-Sized Adapter
# ---------------------------------------------------------------------------


trait MerCallableTween:
    """Zero-vtable `comptime` trait for Pyramid tweens bound into `Configurator`.
    """

    comptime Err: Movable & Deinitable
    comptime Env: HasMemory & Deinitable

    @staticmethod
    def apply(
        mut req: MerRequest[Self.Env],
        next: MerHandler[Self.Err, Self.Env],
    ) -> Effect[MerResponse, MerError[Self.Err], Self.Env]:
        ...


struct TweenBinding[
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    F: def(mut MerRequest[R], MerHandler[E, R]) thin -> Effect[
        MerResponse, MerError[E], R
    ],
](Copyable, ImplicitlyCopyable, MerCallableTween, Movable):
    """Zero-sized adapter binding a `MerTweenFn[E, R]` function at `comptime`.
    """

    comptime Err = Self.E
    comptime Env = Self.R

    def __init__(out self):
        pass

    @staticmethod
    def apply(
        mut req: MerRequest[Self.Env],
        next: MerHandler[Self.Err, Self.Env],
    ) -> Effect[MerResponse, MerError[Self.Err], Self.Env]:
        return Self.F(req, next)


# ---------------------------------------------------------------------------
# 3. Callable Exception / NotFound / Forbidden View Traits & Adapters
# ---------------------------------------------------------------------------


trait MerCallableExceptionView:
    """Zero-vtable `comptime` trait for effectful exception, notfound, and forbidden views.
    """

    comptime Err: Movable & Deinitable
    comptime Env: HasMemory & Deinitable

    @staticmethod
    def handle_exception(
        mut req: MerRequest[Self.Env],
        var err: MerError[Self.Err],
        mut env: Self.Env,
        max_render_bytes: Int,
        subs: MerSubscriberRegistry[Self.Env],
    ) -> Effect[MerResponse, MerError[Self.Err], Self.Env]:
        ...


trait MerSyncCallableExceptionView:
    """Zero-vtable `comptime` trait for pure sync exception, notfound, and forbidden views.
    """

    comptime Env: HasMemory & Deinitable

    @staticmethod
    def handle_exception_sync[
        E: Movable & Deinitable
    ](
        mut req: MerRequest[Self.Env],
        var err: MerError[E],
        max_render_bytes: Int,
        subs: MerSubscriberRegistry[Self.Env],
    ) -> Effect[MerResponse, MerError[E], Self.Env]:
        ...


struct EffectExceptionView[
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    F: def(mut MerRequest[R], var MerError[E], mut R) thin -> Effect[
        MerResponse, MerError[E], R
    ],
](Copyable, ImplicitlyCopyable, MerCallableExceptionView, Movable):
    """Zero-sized adapter binding a full `(mut req, var err, mut env) -> Effect` exception view.
    """

    comptime Err = Self.E
    comptime Env = Self.R

    def __init__(out self):
        pass

    @staticmethod
    def handle_exception(
        mut req: MerRequest[Self.Env],
        var err: MerError[Self.Err],
        mut env: Self.Env,
        max_render_bytes: Int,
        subs: MerSubscriberRegistry[Self.Env],
    ) -> Effect[MerResponse, MerError[Self.Err], Self.Env]:
        _ = max_render_bytes
        _ = subs
        return Self.F(req, err^, env)


struct EffectErrExceptionView[
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    F: def(mut MerRequest[R], var MerError[E]) thin -> Effect[
        MerResponse, MerError[E], R
    ],
](Copyable, ImplicitlyCopyable, MerCallableExceptionView, Movable):
    """Zero-sized adapter binding an effectful `(mut req, var err) -> Effect` exception view.
    """

    comptime Err = Self.E
    comptime Env = Self.R

    def __init__(out self):
        pass

    @staticmethod
    def handle_exception(
        mut req: MerRequest[Self.Env],
        var err: MerError[Self.Err],
        mut env: Self.Env,
        max_render_bytes: Int,
        subs: MerSubscriberRegistry[Self.Env],
    ) -> Effect[MerResponse, MerError[Self.Err], Self.Env]:
        _ = env
        _ = max_render_bytes
        _ = subs
        return Self.F(req, err^)


struct EffectHandlerExceptionView[
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    F: MerHandler[E, R],
](Copyable, ImplicitlyCopyable, MerCallableExceptionView, Movable):
    """Zero-sized adapter binding an effectful `MerHandler[E, R]` as an exception/notfound/forbidden view.
    """

    comptime Err = Self.E
    comptime Env = Self.R

    def __init__(out self):
        pass

    @staticmethod
    def handle_exception(
        mut req: MerRequest[Self.Env],
        var err: MerError[Self.Err],
        mut env: Self.Env,
        max_render_bytes: Int,
        subs: MerSubscriberRegistry[Self.Env],
    ) -> Effect[MerResponse, MerError[Self.Err], Self.Env]:
        _ = err^
        _ = env
        _ = max_render_bytes
        _ = subs
        return Self.F(req)


struct SyncExceptionView[
    R: HasMemory & Deinitable,
    F: def(MerRequest[R]) thin -> MerResponse,
](Copyable, ImplicitlyCopyable, MerSyncCallableExceptionView, Movable):
    """Zero-sized adapter binding a read-only sync `def(MerRequest[R]) -> MerResponse` exception view.
    """

    comptime Env = Self.R

    def __init__(out self):
        pass

    @staticmethod
    def handle_exception_sync[
        E: Movable & Deinitable
    ](
        mut req: MerRequest[Self.Env],
        var err: MerError[E],
        max_render_bytes: Int,
        subs: MerSubscriberRegistry[Self.Env],
    ) -> Effect[MerResponse, MerError[E], Self.Env]:
        _ = err^
        _ = max_render_bytes
        _ = subs
        var resp = Self.F(req)
        return req.succeed[MerResponse, E](resp^)


struct SyncMutExceptionView[
    R: HasMemory & Deinitable,
    F: def(mut MerRequest[R]) thin -> MerResponse,
](Copyable, ImplicitlyCopyable, MerSyncCallableExceptionView, Movable):
    """Zero-sized adapter binding a mutable sync `def(mut MerRequest[R]) -> MerResponse` exception view.
    """

    comptime Env = Self.R

    def __init__(out self):
        pass

    @staticmethod
    def handle_exception_sync[
        E: Movable & Deinitable
    ](
        mut req: MerRequest[Self.Env],
        var err: MerError[E],
        max_render_bytes: Int,
        subs: MerSubscriberRegistry[Self.Env],
    ) -> Effect[MerResponse, MerError[E], Self.Env]:
        _ = err^
        _ = max_render_bytes
        _ = subs
        var resp = Self.F(req)
        return req.succeed[MerResponse, E](resp^)


struct SyncHtmlExceptionView[
    R: HasMemory & Deinitable,
    Node: HtmlNode,
    F: def(MerRequest[R]) thin -> Node,
](Copyable, ImplicitlyCopyable, MerSyncCallableExceptionView, Movable):
    """Zero-sized adapter binding a read-only sync `def(MerRequest[R]) -> Node` exception view
    rendered through `HtmlRenderer[Node]` preserving `err`'s HTTP status code and firing `BeforeRender`.
    """

    comptime Env = Self.R

    def __init__(out self):
        pass

    @staticmethod
    def handle_exception_sync[
        E: Movable & Deinitable
    ](
        mut req: MerRequest[Self.Env],
        var err: MerError[E],
        max_render_bytes: Int,
        subs: MerSubscriberRegistry[Self.Env],
    ) -> Effect[MerResponse, MerError[E], Self.Env]:
        var status = err.to_http_error().status_code
        _ = err^
        var node = Self.F(req)
        var ctx_kind = req.context_type_name.copy()
        return render_to_response_effect[HtmlRenderer[Self.Node], E, Self.Env](
            HtmlRenderer[Self.Node](status_code=status),
            node,
            req,
            subs,
            max_render_bytes,
            ctx_kind,
        )


struct SyncMutHtmlExceptionView[
    R: HasMemory & Deinitable,
    Node: HtmlNode,
    F: def(mut MerRequest[R]) thin -> Node,
](Copyable, ImplicitlyCopyable, MerSyncCallableExceptionView, Movable):
    """Zero-sized adapter binding a mutable sync `def(mut MerRequest[R]) -> Node` exception view
    rendered through `HtmlRenderer[Node]` preserving `err`'s HTTP status code (unless overridden via
    `req.response.set_status(...)`) and firing `BeforeRender`.
    """

    comptime Env = Self.R

    def __init__(out self):
        pass

    @staticmethod
    def handle_exception_sync[
        E: Movable & Deinitable
    ](
        mut req: MerRequest[Self.Env],
        var err: MerError[E],
        max_render_bytes: Int,
        subs: MerSubscriberRegistry[Self.Env],
    ) -> Effect[MerResponse, MerError[E], Self.Env]:
        var status = err.to_http_error().status_code
        _ = err^
        var node = Self.F(req)
        var ctx_kind = req.context_type_name.copy()
        return render_to_response_effect[HtmlRenderer[Self.Node], E, Self.Env](
            HtmlRenderer[Self.Node](status_code=status),
            node,
            req,
            subs,
            max_render_bytes,
            ctx_kind,
        )


struct SyncJsonWritableExceptionView[
    R: HasMemory & Deinitable,
    T: MerJsonWritable,
    F: def(MerRequest[R]) thin -> T,
](Copyable, ImplicitlyCopyable, MerSyncCallableExceptionView, Movable):
    """Zero-sized adapter binding a read-only sync `def(MerRequest[R]) -> T` exception view
    rendered through `JsonWritableRenderer[T]` preserving `err`'s HTTP status code and firing `BeforeRender`.
    """

    comptime Env = Self.R

    def __init__(out self):
        pass

    @staticmethod
    def handle_exception_sync[
        E: Movable & Deinitable
    ](
        mut req: MerRequest[Self.Env],
        var err: MerError[E],
        max_render_bytes: Int,
        subs: MerSubscriberRegistry[Self.Env],
    ) -> Effect[MerResponse, MerError[E], Self.Env]:
        var status = err.to_http_error().status_code
        _ = err^
        var value = Self.F(req)
        var ctx_kind = req.context_type_name.copy()
        return render_to_response_effect[
            JsonWritableRenderer[Self.T], E, Self.Env
        ](
            JsonWritableRenderer[Self.T](status_code=status),
            value,
            req,
            subs,
            max_render_bytes,
            ctx_kind,
        )


struct SyncMutJsonWritableExceptionView[
    R: HasMemory & Deinitable,
    T: MerJsonWritable,
    F: def(mut MerRequest[R]) thin -> T,
](Copyable, ImplicitlyCopyable, MerSyncCallableExceptionView, Movable):
    """Zero-sized adapter binding a mutable sync `def(mut MerRequest[R]) -> T` exception view
    rendered through `JsonWritableRenderer[T]` preserving `err`'s HTTP status code (unless overridden
    via `req.response.set_status(...)`) and firing `BeforeRender`.
    """

    comptime Env = Self.R

    def __init__(out self):
        pass

    @staticmethod
    def handle_exception_sync[
        E: Movable & Deinitable
    ](
        mut req: MerRequest[Self.Env],
        var err: MerError[E],
        max_render_bytes: Int,
        subs: MerSubscriberRegistry[Self.Env],
    ) -> Effect[MerResponse, MerError[E], Self.Env]:
        var status = err.to_http_error().status_code
        _ = err^
        var value = Self.F(req)
        var ctx_kind = req.context_type_name.copy()
        return render_to_response_effect[
            JsonWritableRenderer[Self.T], E, Self.Env
        ](
            JsonWritableRenderer[Self.T](status_code=status),
            value,
            req,
            subs,
            max_render_bytes,
            ctx_kind,
        )


# ---------------------------------------------------------------------------
# 4. Callable Lifecycle Subscriber Trait & Zero-Sized Adapter
# ---------------------------------------------------------------------------


trait MerBeforeRenderCallable:
    """Zero-vtable `comptime` trait for `EVENT_BEFORE_RENDER` subscribers."""

    @staticmethod
    def fire(mut ev: BeforeRenderEvent):
        ...


struct BeforeRenderBinding[F: def(mut BeforeRenderEvent) thin -> None](
    Copyable, ImplicitlyCopyable, MerBeforeRenderCallable, Movable
):
    """Zero-sized adapter binding a `BeforeRenderSubscriberFn` function."""

    def __init__(out self):
        pass

    @staticmethod
    def fire(mut ev: BeforeRenderEvent):
        Self.F(ev)


# ---------------------------------------------------------------------------
# 5. Callable WebSocket View Trait & Zero-Sized Adapter
# ---------------------------------------------------------------------------


trait MerCallableWsView:
    """Zero-vtable `comptime` trait for WebSocket route views."""

    comptime Err: Movable & Deinitable
    comptime Env: HasMemory & Deinitable

    @staticmethod
    def invoke_ws(
        mut req: MerRequest[Self.Env],
        var session: MerWebSocketSession[WS_CONNECTING],
    ) -> Effect[NoneType, MerError[Self.Err], Self.Env]:
        ...


struct WsViewBinding[
    E: Movable & Deinitable,
    R: HasAsgiRequest & Deinitable,
    F: MerWsHandler[E, R],
](Copyable, ImplicitlyCopyable, MerCallableWsView, Movable):
    """Zero-sized adapter binding a `MerWsHandler[E, R]` function."""

    comptime Err = Self.E
    comptime Env = Self.R

    def __init__(out self):
        pass

    @staticmethod
    def invoke_ws(
        mut req: MerRequest[Self.Env],
        var session: MerWebSocketSession[WS_CONNECTING],
    ) -> Effect[NoneType, MerError[Self.Err], Self.Env]:
        return Self.F(req, session^)


# ---------------------------------------------------------------------------
# 6. Auto-Dispatched Static Asset & Locale Bundle Source Traits
# ---------------------------------------------------------------------------


trait MerStaticAssetSource:
    """Zero-vtable `comptime` trait for auto-dispatched static asset sources (`add_static_view`).
    """

    @staticmethod
    def try_serve[
        E: Movable & Deinitable,
        R: HasAsgiRequest & HasAsgiPayloadMemory & Deinitable,
    ](
        scope: AsgiScope,
        c: EffectConstruction[MerError[E], R],
    ) -> Optional[
        Effect[NoneType, MerError[E], R]
    ]:
        ...


trait MerLocaleBundleSource:
    """Zero-vtable `comptime` trait for auto-dispatched locale JSON bundle sources (`add_locales`).
    """

    @staticmethod
    def try_serve[
        E: Movable & Deinitable,
        R: HasAsgiRequest & HasAsgiPayloadMemory & Deinitable,
    ](
        scope: AsgiScope,
        c: EffectConstruction[MerError[E], R],
    ) -> Optional[
        Effect[NoneType, MerError[E], R]
    ]:
        ...
