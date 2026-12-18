"""Zero-vtable `comptime` callable binding traits & zero-sized adapters for `@mpkgs/mer`
(`mer.views.bindings`).

Replaces phantom marker structs with real Mojo function bindings stored inside
`MerActionSpec.TargetType` and dispatched at `comptime` via `conforms_to(...)`:
- Sync Views (env-agnostic, zero `[R]` parameter): `MerSyncCallableView`, `SyncReadView`,
  `SyncMutView`, `SyncReadStringView`, `SyncMutStringView`, `SyncReadHtmlView`,
  `SyncMutHtmlView`, `SyncReadJsonWritableView`, `SyncMutJsonWritableView`,
  `RenderedSyncView`.
- Effect Views (request-first & env-first `def(mut R)`): `MerEffectCallableView`,
  `SyncRaisingView`, `EffectView`, `EffectEnvView`, `SyncRaisingHtmlView`, `EffectHtmlView`,
  `EffectEnvHtmlView`, `SyncRaisingJsonWritableView`, `EffectJsonWritableView`,
  `EffectEnvJsonWritableView`.
- Tweens & Factories: `MerCallableTween`, `TweenBinding`, `MerTweenFactory`.
- View Decorators: `MerViewDecorator`, `DecoratorBinding`.
- Exception / NotFound / Forbidden views: `MerCallableExceptionView`,
  `MerSyncCallableExceptionView`, `EffectExceptionView`, `EffectErrExceptionView`,
  `EffectHandlerExceptionView`, `EffectEnvExceptionView`, `EffectEnvHandlerExceptionView`,
  `SyncExceptionView`, `SyncMutExceptionView`, `SyncHtmlExceptionView`,
  `SyncMutHtmlExceptionView`, `SyncJsonWritableExceptionView`,
  `SyncMutJsonWritableExceptionView`.
- All 6 Pyramid Lifecycle Subscribers: `MerBeforeRenderCallable`, `BeforeRenderBinding`,
  `ApplicationCreatedBinding`, `NewRequestBinding`, `BeforeTraversalBinding`,
  `ContextFoundBinding`, `NewResponseBinding`.
- Linear WebSocket views: `MerCallableWsView`, `WsViewBinding`, `WsEnvViewBinding`.
- Static asset & locale bundle auto-dispatch sources: `MerStaticAssetSource`,
  `MerLocaleBundleSource`.

All traits follow Mojo 1.3.0's associated `comptime` type convention (`Env`, `Err`)
with zero vtables, zero heap closures, zero magic numbers, and zero silent clamps.
"""

from std.builtin.rebind import rebind, rebind_var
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
    WsPhase,
)
from effect_html import HtmlNode
from ..config import HasMerRequest
from ..events import (
    BeforeRenderEvent,
    BeforeRenderSubscriberFn,
    MerBeforeRenderSubscriber,
    MerSubscriberRegistry,
)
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
from .compose import MerEnvHandler, MerEnvMiddleware, MerHandler
from .websocket import (
    MerEnvWsHandler,
    MerWebSocketSession,
    MerWsHandler,
    retire_ws_session,
)


# ---------------------------------------------------------------------------
# 1. Callable View Traits & Zero-Sized Adapters
# ---------------------------------------------------------------------------


trait MerSyncCallableView:
    """Zero-vtable `comptime` trait for env-agnostic synchronous views bound into `Configurator`.
    """

    @staticmethod
    def invoke_sync[
        E: Movable & Deinitable, R: HasMemory & Deinitable
    ](
        mut req: MerRequest,
        max_render_bytes: Int,
        subs: MerSubscriberRegistry,
    ) -> Effect[MerResponse, MerError[E], R]:
        ...


trait MerEnvEffectCallableView:
    """Zero-vtable `comptime` trait for env-first effectful views that access and mutate
    `env.mer_request()` directly without cloning `MerRequest` across the call boundary.
    """

    comptime Err: Movable & Deinitable
    comptime Env: HasMerRequest & Deinitable

    @staticmethod
    def invoke_env_effect(
        mut env: Self.Env,
        max_render_bytes: Int,
        subs: MerSubscriberRegistry,
    ) -> Effect[MerResponse, MerError[Self.Err], Self.Env]:
        ...


trait MerEffectCallableView:
    """Zero-vtable `comptime` trait for effectful (or raising) views bound into `Configurator`.
    """

    comptime Err: Movable & Deinitable
    comptime Env: HasMemory & Deinitable

    @staticmethod
    def invoke_effect(
        mut req: MerRequest,
        mut env: Self.Env,
        max_render_bytes: Int,
        subs: MerSubscriberRegistry,
    ) -> Effect[MerResponse, MerError[Self.Err], Self.Env]:
        ...


struct SyncReadView[
    F: def(MerRequest) thin -> MerResponse,
](Copyable, ImplicitlyCopyable, MerSyncCallableView, Movable):
    """Zero-sized adapter binding a read-only sync `def(MerRequest) -> MerResponse` view.
    """

    def __init__(out self):
        pass

    @staticmethod
    def invoke_sync[
        E: Movable & Deinitable, R: HasMemory & Deinitable
    ](
        mut req: MerRequest,
        max_render_bytes: Int,
        subs: MerSubscriberRegistry,
    ) -> Effect[MerResponse, MerError[E], R]:
        _ = max_render_bytes
        _ = subs
        var resp = Self.F(req)
        return req.succeed[MerResponse, E, R](resp^)


struct SyncMutView[
    F: def(mut MerRequest) thin -> MerResponse,
](Copyable, ImplicitlyCopyable, MerSyncCallableView, Movable):
    """Zero-sized adapter binding a mutable sync `def(mut MerRequest) -> MerResponse` view.
    """

    def __init__(out self):
        pass

    @staticmethod
    def invoke_sync[
        E: Movable & Deinitable, R: HasMemory & Deinitable
    ](
        mut req: MerRequest,
        max_render_bytes: Int,
        subs: MerSubscriberRegistry,
    ) -> Effect[MerResponse, MerError[E], R]:
        _ = max_render_bytes
        _ = subs
        var resp = Self.F(req)
        return req.succeed[MerResponse, E, R](resp^)


struct SyncReadStringView[
    F: def(MerRequest) thin -> String,
](Copyable, ImplicitlyCopyable, MerSyncCallableView, Movable):
    """Zero-sized adapter binding a read-only sync `def(MerRequest) -> String` view
    rendered through `StringRenderer` + `render_to_response_effect` (firing `BeforeRender`).
    """

    def __init__(out self):
        pass

    @staticmethod
    def invoke_sync[
        E: Movable & Deinitable, R: HasMemory & Deinitable
    ](
        mut req: MerRequest,
        max_render_bytes: Int,
        subs: MerSubscriberRegistry,
    ) -> Effect[MerResponse, MerError[E], R]:
        var value = Self.F(req)
        return render_to_response_effect[StringRenderer, E, R](
            StringRenderer(), value, req, subs, max_render_bytes
        )


struct SyncMutStringView[
    F: def(mut MerRequest) thin -> String,
](Copyable, ImplicitlyCopyable, MerSyncCallableView, Movable):
    """Zero-sized adapter binding a mutable sync `def(mut MerRequest) -> String` view
    rendered through `StringRenderer` + `render_to_response_effect` (firing `BeforeRender`).
    """

    def __init__(out self):
        pass

    @staticmethod
    def invoke_sync[
        E: Movable & Deinitable, R: HasMemory & Deinitable
    ](
        mut req: MerRequest,
        max_render_bytes: Int,
        subs: MerSubscriberRegistry,
    ) -> Effect[MerResponse, MerError[E], R]:
        var value = Self.F(req)
        return render_to_response_effect[StringRenderer, E, R](
            StringRenderer(), value, req, subs, max_render_bytes
        )


def _lift_sync_raising_err[
    SrcE: Movable & Deinitable, DstE: Movable & Deinitable
](var err: MerError[SrcE]) -> MerError[DstE]:
    comptime if SrcE == DstE:
        return rebind_var[MerError[DstE]](err^)
    elif SrcE == NoneType:
        return err^.lift_framework_error[DstE]()
    else:
        comptime assert False, (
            "ViewErrorMismatch: raising sync view error domain must match"
            " app E (or be NoneType)"
        )


struct SyncRaisingView[
    Err: Movable & Deinitable,
    F: def(mut MerRequest) thin raises MerError[Err] -> MerResponse,
](Copyable, ImplicitlyCopyable, MerSyncCallableView, Movable):
    """Zero-sized env-agnostic adapter binding a raising sync
    `def(mut MerRequest) raises MerError[Err] -> MerResponse` view.
    """

    def __init__(out self):
        pass

    @staticmethod
    def invoke_sync[
        E: Movable & Deinitable, R: HasMemory & Deinitable
    ](
        mut req: MerRequest,
        max_render_bytes: Int,
        subs: MerSubscriberRegistry,
    ) -> Effect[MerResponse, MerError[E], R]:
        _ = max_render_bytes
        _ = subs
        try:
            var resp = Self.F(req)
            return req.succeed[MerResponse, E, R](resp^)
        except err:
            return req.fail[MerResponse, E, R](
                _lift_sync_raising_err[Self.Err, E](err^)
            )


struct EffectView[
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    F: MerHandler[E, R],
](Copyable, ImplicitlyCopyable, MerEffectCallableView, Movable):
    """Zero-sized adapter binding a request-first effectful `MerHandler[E, R]` view."""

    comptime Err = Self.E
    comptime Env = Self.R

    def __init__(out self):
        pass

    @staticmethod
    def invoke_effect(
        mut req: MerRequest,
        mut env: Self.Env,
        max_render_bytes: Int,
        subs: MerSubscriberRegistry,
    ) -> Effect[MerResponse, MerError[Self.Err], Self.Env]:
        _ = env
        _ = max_render_bytes
        _ = subs
        return Self.F(req)


struct EffectEnvView[
    E: Movable & Deinitable,
    R: HasMerRequest & Deinitable,
    F: MerEnvHandler[E, R],
](
    Copyable,
    ImplicitlyCopyable,
    MerEffectCallableView,
    MerEnvEffectCallableView,
    Movable,
):
    """Zero-sized adapter binding an env-first effectful `def(mut R) -> Effect[MerResponse, ...]` view."""

    comptime Err = Self.E
    comptime Env = Self.R

    def __init__(out self):
        pass

    @staticmethod
    def invoke_env_effect(
        mut env: Self.Env,
        max_render_bytes: Int,
        subs: MerSubscriberRegistry,
    ) -> Effect[MerResponse, MerError[Self.Err], Self.Env]:
        _ = max_render_bytes
        _ = subs
        return Self.F(env)

    @staticmethod
    def invoke_effect(
        mut req: MerRequest,
        mut env: Self.Env,
        max_render_bytes: Int,
        subs: MerSubscriberRegistry,
    ) -> Effect[MerResponse, MerError[Self.Err], Self.Env]:
        _ = req
        return Self.invoke_env_effect(env, max_render_bytes, subs)


struct EffectReqEnvView[
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    F: def(mut MerRequest, mut R) thin -> Effect[MerResponse, MerError[E], R],
](Copyable, ImplicitlyCopyable, MerEffectCallableView, Movable):
    """Zero-sized adapter binding a `(mut MerRequest, mut R) -> Effect[MerResponse, ...]` view."""

    comptime Err = Self.E
    comptime Env = Self.R

    def __init__(out self):
        pass

    @staticmethod
    def invoke_effect(
        mut req: MerRequest,
        mut env: Self.Env,
        max_render_bytes: Int,
        subs: MerSubscriberRegistry,
    ) -> Effect[MerResponse, MerError[Self.Err], Self.Env]:
        _ = max_render_bytes
        _ = subs
        return Self.F(req, env)


# ---------------------------------------------------------------------------
# 1b. Owned Effect-Rendering Capture & Direct `HtmlNode` / `MerJsonWritable` Views
# ---------------------------------------------------------------------------


struct _EffectRenderCapture(Movable, UnsafeAuditedCapture):
    """Owned capture carried into `flat_map_once_with_storage` to render an
    asynchronously produced `HtmlNode` or `MerJsonWritable` into a `MerResponse`,
    firing `BeforeRender` subscribers and merging staged `req.response` metadata.
    """

    var construction: PreparedMemory
    var payload_alloc: RegionAllocator
    var subs: MerSubscriberRegistry
    var render_ctx: MerRenderContext
    var draft: MerResponseDraft
    var max_render_bytes: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[PreparedMemory]()
        require_owned_capture[RegionAllocator]()
        MerSubscriberRegistry.audit_capture()
        MerRenderContext.audit_capture()
        MerResponseDraft.audit_capture()

    def __init__(
        out self,
        var construction: PreparedMemory,
        var payload_alloc: RegionAllocator,
        var subs: MerSubscriberRegistry,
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
    var cap: _EffectRenderCapture,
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
    var cap: _EffectRenderCapture,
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
    Node: HtmlNode,
    F: def(MerRequest) thin -> Node,
](Copyable, ImplicitlyCopyable, MerSyncCallableView, Movable):
    """Zero-sized adapter binding a read-only sync `def(MerRequest) -> Node` view
    rendered through `HtmlRenderer[Node]` + `render_to_response_effect` (firing `BeforeRender`).
    """

    def __init__(out self):
        pass

    @staticmethod
    def invoke_sync[
        E: Movable & Deinitable, R: HasMemory & Deinitable
    ](
        mut req: MerRequest,
        max_render_bytes: Int,
        subs: MerSubscriberRegistry,
    ) -> Effect[MerResponse, MerError[E], R]:
        var node = Self.F(req)
        var ctx_kind = req.context_type_name.copy()
        return render_to_response_effect[HtmlRenderer[Self.Node], E, R](
            HtmlRenderer[Self.Node](),
            node,
            req,
            subs,
            max_render_bytes,
            ctx_kind,
        )


struct SyncMutHtmlView[
    Node: HtmlNode,
    F: def(mut MerRequest) thin -> Node,
](Copyable, ImplicitlyCopyable, MerSyncCallableView, Movable):
    """Zero-sized adapter binding a mutable sync `def(mut MerRequest) -> Node` view
    rendered through `HtmlRenderer[Node]` + `render_to_response_effect` (firing `BeforeRender`).
    """

    def __init__(out self):
        pass

    @staticmethod
    def invoke_sync[
        E: Movable & Deinitable, R: HasMemory & Deinitable
    ](
        mut req: MerRequest,
        max_render_bytes: Int,
        subs: MerSubscriberRegistry,
    ) -> Effect[MerResponse, MerError[E], R]:
        var node = Self.F(req)
        var ctx_kind = req.context_type_name.copy()
        return render_to_response_effect[HtmlRenderer[Self.Node], E, R](
            HtmlRenderer[Self.Node](),
            node,
            req,
            subs,
            max_render_bytes,
            ctx_kind,
        )


struct SyncRaisingHtmlView[
    Err: Movable & Deinitable,
    Node: HtmlNode,
    F: def(mut MerRequest) thin raises MerError[Err] -> Node,
](Copyable, ImplicitlyCopyable, MerSyncCallableView, Movable):
    """Zero-sized env-agnostic adapter binding a raising sync
    `def(mut MerRequest) raises MerError[Err] -> Node` view rendered through `HtmlRenderer[Node]`.
    """

    def __init__(out self):
        pass

    @staticmethod
    def invoke_sync[
        E: Movable & Deinitable, R: HasMemory & Deinitable
    ](
        mut req: MerRequest,
        max_render_bytes: Int,
        subs: MerSubscriberRegistry,
    ) -> Effect[MerResponse, MerError[E], R]:
        try:
            var node = Self.F(req)
            var ctx_kind = req.context_type_name.copy()
            return render_to_response_effect[HtmlRenderer[Self.Node], E, R](
                HtmlRenderer[Self.Node](),
                node,
                req,
                subs,
                max_render_bytes,
                ctx_kind,
            )
        except err:
            return req.fail[MerResponse, E, R](
                _lift_sync_raising_err[Self.Err, E](err^)
            )


struct EffectHtmlView[
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    Node: HtmlNode,
    F: def(mut MerRequest) thin -> Effect[Node, MerError[E], R],
](Copyable, ImplicitlyCopyable, MerEffectCallableView, Movable):
    """Zero-sized adapter binding a request-first effectful `def(mut MerRequest) -> Effect[Node, ...]`
    view rendered through `HtmlRenderer[Node]` via `flat_map_once_with_storage`.
    """

    comptime Err = Self.E
    comptime Env = Self.R

    def __init__(out self):
        pass

    @staticmethod
    def invoke_effect(
        mut req: MerRequest,
        mut env: Self.Env,
        max_render_bytes: Int,
        subs: MerSubscriberRegistry,
    ) -> Effect[MerResponse, MerError[Self.Err], Self.Env]:
        _ = env
        var eff = Self.F(req)
        var c: EffectConstruction[MerError[Self.Err], Self.Env]
        var c_mem: PreparedMemory
        var p_alloc: RegionAllocator
        try:
            c = req.effect_construction[Self.Err, Self.Env]()
            c_mem = req.construction_memory().try_clone()
            p_alloc = req.payload_allocator().try_clone()
        except mem_err:
            _ = eff^
            return Effect[MerResponse, MerError[Self.Err], Self.Env].refused(
                mem_err^, _mer_on_memory[Self.Err]
            )
        var active_name = active_renderer_name[HtmlRenderer[Self.Node]](req)
        var render_ctx = MerRenderContext.from_request(
            req, active_name, max_render_bytes, req.context_type_name
        )
        var cap = _EffectRenderCapture(
            c_mem^,
            p_alloc^,
            subs.copy(),
            render_ctx^,
            req.response.copy(),
            max_render_bytes,
        )
        return eff^.flat_map_once_with_storage[
            _EffectRenderCapture,
            MerResponse,
            _render_effect_html[Self.Err, Self.Env, Self.Node],
        ](c, cap^)


struct EffectEnvHtmlView[
    E: Movable & Deinitable,
    R: HasMerRequest & Deinitable,
    Node: HtmlNode,
    F: def(mut R) thin -> Effect[Node, MerError[E], R],
](
    Copyable,
    ImplicitlyCopyable,
    MerEffectCallableView,
    MerEnvEffectCallableView,
    Movable,
):
    """Zero-sized adapter binding an env-first effectful `def(mut R) -> Effect[Node, ...]`
    view rendered through `HtmlRenderer[Node]` via `flat_map_once_with_storage`.
    """

    comptime Err = Self.E
    comptime Env = Self.R

    def __init__(out self):
        pass

    @staticmethod
    def invoke_env_effect(
        mut env: Self.Env,
        max_render_bytes: Int,
        subs: MerSubscriberRegistry,
    ) -> Effect[MerResponse, MerError[Self.Err], Self.Env]:
        var eff = Self.F(env)
        ref live_req = env.mer_request()
        var c: EffectConstruction[MerError[Self.Err], Self.Env]
        var c_mem: PreparedMemory
        var p_alloc: RegionAllocator
        try:
            c = live_req.effect_construction[Self.Err, Self.Env]()
            c_mem = live_req.construction_memory().try_clone()
            p_alloc = live_req.payload_allocator().try_clone()
        except mem_err:
            _ = eff^
            return Effect[MerResponse, MerError[Self.Err], Self.Env].refused(
                mem_err^, _mer_on_memory[Self.Err]
            )
        var active_name = active_renderer_name[HtmlRenderer[Self.Node]](
            live_req
        )
        var render_ctx = MerRenderContext.from_request(
            live_req, active_name, max_render_bytes, live_req.context_type_name
        )
        var cap = _EffectRenderCapture(
            c_mem^,
            p_alloc^,
            subs.copy(),
            render_ctx^,
            live_req.response.copy(),
            max_render_bytes,
        )
        return eff^.flat_map_once_with_storage[
            _EffectRenderCapture,
            MerResponse,
            _render_effect_html[Self.Err, Self.Env, Self.Node],
        ](c, cap^)

    @staticmethod
    def invoke_effect(
        mut req: MerRequest,
        mut env: Self.Env,
        max_render_bytes: Int,
        subs: MerSubscriberRegistry,
    ) -> Effect[MerResponse, MerError[Self.Err], Self.Env]:
        _ = req
        return Self.invoke_env_effect(env, max_render_bytes, subs)


struct SyncReadJsonWritableView[
    T: MerJsonWritable,
    F: def(MerRequest) thin -> T,
](Copyable, ImplicitlyCopyable, MerSyncCallableView, Movable):
    """Zero-sized adapter binding a read-only sync `def(MerRequest) -> T` view
    rendered through `JsonWritableRenderer[T]` + `render_to_response_effect` (firing `BeforeRender`).
    """

    def __init__(out self):
        pass

    @staticmethod
    def invoke_sync[
        E: Movable & Deinitable, R: HasMemory & Deinitable
    ](
        mut req: MerRequest,
        max_render_bytes: Int,
        subs: MerSubscriberRegistry,
    ) -> Effect[MerResponse, MerError[E], R]:
        var value = Self.F(req)
        var ctx_kind = req.context_type_name.copy()
        return render_to_response_effect[JsonWritableRenderer[Self.T], E, R](
            JsonWritableRenderer[Self.T](),
            value,
            req,
            subs,
            max_render_bytes,
            ctx_kind,
        )


struct SyncMutJsonWritableView[
    T: MerJsonWritable,
    F: def(mut MerRequest) thin -> T,
](Copyable, ImplicitlyCopyable, MerSyncCallableView, Movable):
    """Zero-sized adapter binding a mutable sync `def(mut MerRequest) -> T` view
    rendered through `JsonWritableRenderer[T]` + `render_to_response_effect` (firing `BeforeRender`).
    """

    def __init__(out self):
        pass

    @staticmethod
    def invoke_sync[
        E: Movable & Deinitable, R: HasMemory & Deinitable
    ](
        mut req: MerRequest,
        max_render_bytes: Int,
        subs: MerSubscriberRegistry,
    ) -> Effect[MerResponse, MerError[E], R]:
        var value = Self.F(req)
        var ctx_kind = req.context_type_name.copy()
        return render_to_response_effect[JsonWritableRenderer[Self.T], E, R](
            JsonWritableRenderer[Self.T](),
            value,
            req,
            subs,
            max_render_bytes,
            ctx_kind,
        )


struct SyncRaisingJsonWritableView[
    Err: Movable & Deinitable,
    T: MerJsonWritable,
    F: def(mut MerRequest) thin raises MerError[Err] -> T,
](Copyable, ImplicitlyCopyable, MerSyncCallableView, Movable):
    """Zero-sized env-agnostic adapter binding a raising sync
    `def(mut MerRequest) raises MerError[Err] -> T` view rendered through `JsonWritableRenderer[T]`.
    """

    def __init__(out self):
        pass

    @staticmethod
    def invoke_sync[
        E: Movable & Deinitable, R: HasMemory & Deinitable
    ](
        mut req: MerRequest,
        max_render_bytes: Int,
        subs: MerSubscriberRegistry,
    ) -> Effect[MerResponse, MerError[E], R]:
        try:
            var value = Self.F(req)
            var ctx_kind = req.context_type_name.copy()
            return render_to_response_effect[
                JsonWritableRenderer[Self.T], E, R
            ](
                JsonWritableRenderer[Self.T](),
                value,
                req,
                subs,
                max_render_bytes,
                ctx_kind,
            )
        except err:
            return req.fail[MerResponse, E, R](
                _lift_sync_raising_err[Self.Err, E](err^)
            )


struct EffectJsonWritableView[
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    T: MerJsonWritable,
    F: def(mut MerRequest) thin -> Effect[T, MerError[E], R],
](Copyable, ImplicitlyCopyable, MerEffectCallableView, Movable):
    """Zero-sized adapter binding a request-first effectful `def(mut MerRequest) -> Effect[T, ...]`
    view rendered through `JsonWritableRenderer[T]` via `flat_map_once_with_storage`.
    """

    comptime Err = Self.E
    comptime Env = Self.R

    def __init__(out self):
        pass

    @staticmethod
    def invoke_effect(
        mut req: MerRequest,
        mut env: Self.Env,
        max_render_bytes: Int,
        subs: MerSubscriberRegistry,
    ) -> Effect[MerResponse, MerError[Self.Err], Self.Env]:
        _ = env
        var eff = Self.F(req)
        var c: EffectConstruction[MerError[Self.Err], Self.Env]
        var c_mem: PreparedMemory
        var p_alloc: RegionAllocator
        try:
            c = req.effect_construction[Self.Err, Self.Env]()
            c_mem = req.construction_memory().try_clone()
            p_alloc = req.payload_allocator().try_clone()
        except mem_err:
            _ = eff^
            return Effect[MerResponse, MerError[Self.Err], Self.Env].refused(
                mem_err^, _mer_on_memory[Self.Err]
            )
        var active_name = active_renderer_name[JsonWritableRenderer[Self.T]](
            req
        )
        var render_ctx = MerRenderContext.from_request(
            req, active_name, max_render_bytes, req.context_type_name
        )
        var cap = _EffectRenderCapture(
            c_mem^,
            p_alloc^,
            subs.copy(),
            render_ctx^,
            req.response.copy(),
            max_render_bytes,
        )
        return eff^.flat_map_once_with_storage[
            _EffectRenderCapture,
            MerResponse,
            _render_effect_json_writable[Self.Err, Self.Env, Self.T],
        ](c, cap^)


struct EffectEnvJsonWritableView[
    E: Movable & Deinitable,
    R: HasMerRequest & Deinitable,
    T: MerJsonWritable,
    F: def(mut R) thin -> Effect[T, MerError[E], R],
](
    Copyable,
    ImplicitlyCopyable,
    MerEffectCallableView,
    MerEnvEffectCallableView,
    Movable,
):
    """Zero-sized adapter binding an env-first effectful `def(mut R) -> Effect[T, ...]`
    view rendered through `JsonWritableRenderer[T]` via `flat_map_once_with_storage`.
    """

    comptime Err = Self.E
    comptime Env = Self.R

    def __init__(out self):
        pass

    @staticmethod
    def invoke_env_effect(
        mut env: Self.Env,
        max_render_bytes: Int,
        subs: MerSubscriberRegistry,
    ) -> Effect[MerResponse, MerError[Self.Err], Self.Env]:
        var eff = Self.F(env)
        ref live_req = env.mer_request()
        var c: EffectConstruction[MerError[Self.Err], Self.Env]
        var c_mem: PreparedMemory
        var p_alloc: RegionAllocator
        try:
            c = live_req.effect_construction[Self.Err, Self.Env]()
            c_mem = live_req.construction_memory().try_clone()
            p_alloc = live_req.payload_allocator().try_clone()
        except mem_err:
            _ = eff^
            return Effect[MerResponse, MerError[Self.Err], Self.Env].refused(
                mem_err^, _mer_on_memory[Self.Err]
            )
        var active_name = active_renderer_name[JsonWritableRenderer[Self.T]](
            live_req
        )
        var render_ctx = MerRenderContext.from_request(
            live_req, active_name, max_render_bytes, live_req.context_type_name
        )
        var cap = _EffectRenderCapture(
            c_mem^,
            p_alloc^,
            subs.copy(),
            render_ctx^,
            live_req.response.copy(),
            max_render_bytes,
        )
        return eff^.flat_map_once_with_storage[
            _EffectRenderCapture,
            MerResponse,
            _render_effect_json_writable[Self.Err, Self.Env, Self.T],
        ](c, cap^)

    @staticmethod
    def invoke_effect(
        mut req: MerRequest,
        mut env: Self.Env,
        max_render_bytes: Int,
        subs: MerSubscriberRegistry,
    ) -> Effect[MerResponse, MerError[Self.Err], Self.Env]:
        _ = req
        return Self.invoke_env_effect(env, max_render_bytes, subs)


struct RenderedSyncView[
    T: Movable & Deinitable,
    Renderer: MerRenderer,
    F: def(mut MerRequest) thin -> T,
](Copyable, ImplicitlyCopyable, MerSyncCallableView, Movable):
    """Zero-sized adapter binding a sync `def(mut MerRequest) -> T` view rendered via
    `Renderer` (`StringRenderer`, `ProblemJsonRenderer`, `HtmlRenderer[T]`, or any
    `Defaultable` `MerRenderer` whose `Value == T`) + `render_to_response_effect`.
    """

    def __init__(out self):
        pass

    @staticmethod
    def invoke_sync[
        E: Movable & Deinitable, R: HasMemory & Deinitable
    ](
        mut req: MerRequest,
        max_render_bytes: Int,
        subs: MerSubscriberRegistry,
    ) -> Effect[MerResponse, MerError[E], R]:
        comptime assert (
            Self.Renderer.Value == Self.T
        ), "RenderedSyncView: Renderer.Value must match handler return type T"
        var value = Self.F(req)
        comptime Rend = Self.Renderer
        comptime ValT = Self.T
        comptime if Rend == StringRenderer:
            var renderer = StringRenderer()
            return render_to_response_effect[StringRenderer, E, R](
                renderer,
                rebind[String](value),
                req,
                subs,
                max_render_bytes,
            )
        elif Rend == ProblemJsonRenderer:
            var renderer = ProblemJsonRenderer()
            return render_to_response_effect[ProblemJsonRenderer, E, R](
                renderer,
                rebind[HttpError](value),
                req,
                subs,
                max_render_bytes,
            )
        elif conforms_to(Rend, Defaultable):
            var renderer = Rend()
            return render_to_response_effect[Rend, E, R](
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
                    return render_to_response_effect[HtmlRenderer[ValT], E, R](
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
                            JsonWritableRenderer[ValT], E, R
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
                        JsonWritableRenderer[ValT], E, R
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
# 2. Callable Tween, TweenFactory & View Decorator Traits + Adapters
# ---------------------------------------------------------------------------


trait MerCallableTween:
    """Zero-vtable `comptime` trait for Pyramid tweens bound into `Configurator`.

    Receives live `mut env: Self.Env` (carrying `env.mer_request()`) and a lazy 8-byte
    `thin` `next: MerEnvHandler[Self.Err, Self.Env]` continuation so async pre-processing
    (DB transactions, rate limiting, retries, auth) can defer or skip `next(env)`.
    """

    comptime Err: Movable & Deinitable
    comptime Env: HasMerRequest & Deinitable

    @staticmethod
    def apply(
        mut env: Self.Env,
        next: MerEnvHandler[Self.Err, Self.Env],
    ) -> Effect[MerResponse, MerError[Self.Err], Self.Env]:
        ...


struct TweenBinding[
    E: Movable & Deinitable,
    R: HasMerRequest & Deinitable,
    F: def(mut R, MerEnvHandler[E, R]) thin -> Effect[
        MerResponse, MerError[E], R
    ],
](Copyable, ImplicitlyCopyable, MerCallableTween, Movable):
    """Zero-sized adapter binding an env-first lazy `MerTweenFn[E, R]` at `comptime`."""

    comptime Err = Self.E
    comptime Env = Self.R

    def __init__(out self):
        pass

    @staticmethod
    def apply(
        mut env: Self.Env,
        next: MerEnvHandler[Self.Err, Self.Env],
    ) -> Effect[MerResponse, MerError[Self.Err], Self.Env]:
        return Self.F(env, next)


trait MerTweenFactory:
    """Pyramid `tween_factory(handler, registry)` analogue with startup state initialization
    and lazy `Effect[MerResponse, MerError[Err], Env]` invocation.
    """

    comptime Err: Movable & Deinitable
    comptime Env: HasMerRequest & Deinitable
    comptime State: Movable & Deinitable

    @staticmethod
    def init_state(
        services: Self.Env.ServicesType,
    ) raises MerError[Self.Err] -> Self.State:
        ...

    @staticmethod
    def handle(
        mut env: Self.Env,
        state: Self.State,
        next: MerEnvHandler[Self.Err, Self.Env],
    ) -> Effect[MerResponse, MerError[Self.Err], Self.Env]:
        ...


trait MerViewDecorator:
    """Zero-vtable `comptime` trait for Pyramid per-view `decorator=` wrappers."""

    comptime Err: Movable & Deinitable
    comptime Env: HasMerRequest & Deinitable

    @staticmethod
    def decorate(
        mut env: Self.Env,
        next: MerEnvHandler[Self.Err, Self.Env],
    ) -> Effect[MerResponse, MerError[Self.Err], Self.Env]:
        ...


struct DecoratorBinding[
    E: Movable & Deinitable,
    R: HasMerRequest & Deinitable,
    F: MerEnvMiddleware[E, R],
](Copyable, ImplicitlyCopyable, MerViewDecorator, Movable):
    """Zero-sized adapter binding a `MerEnvMiddleware[E, R]` function as a view `decorator=`."""

    comptime Err = Self.E
    comptime Env = Self.R

    def __init__(out self):
        pass

    @staticmethod
    def decorate(
        mut env: Self.Env,
        next: MerEnvHandler[Self.Err, Self.Env],
    ) -> Effect[MerResponse, MerError[Self.Err], Self.Env]:
        return Self.F(env, next)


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
        mut req: MerRequest,
        var err: MerError[Self.Err],
        mut env: Self.Env,
        max_render_bytes: Int,
        subs: MerSubscriberRegistry,
    ) -> Effect[MerResponse, MerError[Self.Err], Self.Env]:
        ...


trait MerSyncCallableExceptionView:
    """Zero-vtable `comptime` trait for env-agnostic sync exception, notfound, and forbidden views.
    """

    @staticmethod
    def handle_exception_sync[
        E: Movable & Deinitable, R: HasMemory & Deinitable
    ](
        mut req: MerRequest,
        var err: MerError[E],
        max_render_bytes: Int,
        subs: MerSubscriberRegistry,
    ) -> Effect[MerResponse, MerError[E], R]:
        ...


struct EffectExceptionView[
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    F: def(mut MerRequest, var MerError[E], mut R) thin -> Effect[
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
        mut req: MerRequest,
        var err: MerError[Self.Err],
        mut env: Self.Env,
        max_render_bytes: Int,
        subs: MerSubscriberRegistry,
    ) -> Effect[MerResponse, MerError[Self.Err], Self.Env]:
        _ = max_render_bytes
        _ = subs
        return Self.F(req, err^, env)


struct EffectEnvExceptionView[
    E: Movable & Deinitable,
    R: HasMerRequest & Deinitable,
    F: def(mut R, var MerError[E]) thin -> Effect[
        MerResponse, MerError[E], R
    ],
](Copyable, ImplicitlyCopyable, MerCallableExceptionView, Movable):
    """Zero-sized adapter binding an env-first `(mut env, var err) -> Effect` exception view."""

    comptime Err = Self.E
    comptime Env = Self.R

    def __init__(out self):
        pass

    @staticmethod
    def handle_exception(
        mut req: MerRequest,
        var err: MerError[Self.Err],
        mut env: Self.Env,
        max_render_bytes: Int,
        subs: MerSubscriberRegistry,
    ) -> Effect[MerResponse, MerError[Self.Err], Self.Env]:
        _ = req
        _ = max_render_bytes
        _ = subs
        return Self.F(env, err^)


struct EffectEnvHandlerExceptionView[
    E: Movable & Deinitable,
    R: HasMerRequest & Deinitable,
    F: MerEnvHandler[E, R],
](Copyable, ImplicitlyCopyable, MerCallableExceptionView, Movable):
    """Zero-sized adapter binding an env-first `MerEnvHandler[E, R]` as an exception/notfound/forbidden view."""

    comptime Err = Self.E
    comptime Env = Self.R

    def __init__(out self):
        pass

    @staticmethod
    def handle_exception(
        mut req: MerRequest,
        var err: MerError[Self.Err],
        mut env: Self.Env,
        max_render_bytes: Int,
        subs: MerSubscriberRegistry,
    ) -> Effect[MerResponse, MerError[Self.Err], Self.Env]:
        _ = req
        _ = err^
        _ = max_render_bytes
        _ = subs
        return Self.F(env)


struct EffectErrExceptionView[
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    F: def(mut MerRequest, var MerError[E]) thin -> Effect[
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
        mut req: MerRequest,
        var err: MerError[Self.Err],
        mut env: Self.Env,
        max_render_bytes: Int,
        subs: MerSubscriberRegistry,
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
        mut req: MerRequest,
        var err: MerError[Self.Err],
        mut env: Self.Env,
        max_render_bytes: Int,
        subs: MerSubscriberRegistry,
    ) -> Effect[MerResponse, MerError[Self.Err], Self.Env]:
        _ = err^
        _ = env
        _ = max_render_bytes
        _ = subs
        return Self.F(req)


struct SyncExceptionView[
    F: def(MerRequest) thin -> MerResponse,
](Copyable, ImplicitlyCopyable, MerSyncCallableExceptionView, Movable):
    """Zero-sized adapter binding a read-only sync `def(MerRequest) -> MerResponse` exception view.
    """

    def __init__(out self):
        pass

    @staticmethod
    def handle_exception_sync[
        E: Movable & Deinitable, R: HasMemory & Deinitable
    ](
        mut req: MerRequest,
        var err: MerError[E],
        max_render_bytes: Int,
        subs: MerSubscriberRegistry,
    ) -> Effect[MerResponse, MerError[E], R]:
        _ = err^
        _ = max_render_bytes
        _ = subs
        var resp = Self.F(req)
        return req.succeed[MerResponse, E, R](resp^)


struct SyncMutExceptionView[
    F: def(mut MerRequest) thin -> MerResponse,
](Copyable, ImplicitlyCopyable, MerSyncCallableExceptionView, Movable):
    """Zero-sized adapter binding a mutable sync `def(mut MerRequest) -> MerResponse` exception view.
    """

    def __init__(out self):
        pass

    @staticmethod
    def handle_exception_sync[
        E: Movable & Deinitable, R: HasMemory & Deinitable
    ](
        mut req: MerRequest,
        var err: MerError[E],
        max_render_bytes: Int,
        subs: MerSubscriberRegistry,
    ) -> Effect[MerResponse, MerError[E], R]:
        _ = err^
        _ = max_render_bytes
        _ = subs
        var resp = Self.F(req)
        return req.succeed[MerResponse, E, R](resp^)


struct SyncHtmlExceptionView[
    Node: HtmlNode,
    F: def(MerRequest) thin -> Node,
](Copyable, ImplicitlyCopyable, MerSyncCallableExceptionView, Movable):
    """Zero-sized adapter binding a read-only sync `def(MerRequest) -> Node` exception view
    rendered through `HtmlRenderer[Node]` preserving `err`'s HTTP status code and firing `BeforeRender`.
    """

    def __init__(out self):
        pass

    @staticmethod
    def handle_exception_sync[
        E: Movable & Deinitable, R: HasMemory & Deinitable
    ](
        mut req: MerRequest,
        var err: MerError[E],
        max_render_bytes: Int,
        subs: MerSubscriberRegistry,
    ) -> Effect[MerResponse, MerError[E], R]:
        var status = err.to_http_error().status_code
        _ = err^
        var node = Self.F(req)
        var ctx_kind = req.context_type_name.copy()
        return render_to_response_effect[HtmlRenderer[Self.Node], E, R](
            HtmlRenderer[Self.Node](status_code=status),
            node,
            req,
            subs,
            max_render_bytes,
            ctx_kind,
        )


struct SyncMutHtmlExceptionView[
    Node: HtmlNode,
    F: def(mut MerRequest) thin -> Node,
](Copyable, ImplicitlyCopyable, MerSyncCallableExceptionView, Movable):
    """Zero-sized adapter binding a mutable sync `def(mut MerRequest) -> Node` exception view
    rendered through `HtmlRenderer[Node]` preserving `err`'s HTTP status code and firing `BeforeRender`.
    """

    def __init__(out self):
        pass

    @staticmethod
    def handle_exception_sync[
        E: Movable & Deinitable, R: HasMemory & Deinitable
    ](
        mut req: MerRequest,
        var err: MerError[E],
        max_render_bytes: Int,
        subs: MerSubscriberRegistry,
    ) -> Effect[MerResponse, MerError[E], R]:
        var status = err.to_http_error().status_code
        _ = err^
        var node = Self.F(req)
        var ctx_kind = req.context_type_name.copy()
        return render_to_response_effect[HtmlRenderer[Self.Node], E, R](
            HtmlRenderer[Self.Node](status_code=status),
            node,
            req,
            subs,
            max_render_bytes,
            ctx_kind,
        )


struct SyncJsonWritableExceptionView[
    T: MerJsonWritable,
    F: def(MerRequest) thin -> T,
](Copyable, ImplicitlyCopyable, MerSyncCallableExceptionView, Movable):
    """Zero-sized adapter binding a read-only sync `def(MerRequest) -> T` exception view
    rendered through `JsonWritableRenderer[T]` preserving `err`'s HTTP status code and firing `BeforeRender`.
    """

    def __init__(out self):
        pass

    @staticmethod
    def handle_exception_sync[
        E: Movable & Deinitable, R: HasMemory & Deinitable
    ](
        mut req: MerRequest,
        var err: MerError[E],
        max_render_bytes: Int,
        subs: MerSubscriberRegistry,
    ) -> Effect[MerResponse, MerError[E], R]:
        var status = err.to_http_error().status_code
        _ = err^
        var value = Self.F(req)
        var ctx_kind = req.context_type_name.copy()
        return render_to_response_effect[JsonWritableRenderer[Self.T], E, R](
            JsonWritableRenderer[Self.T](status_code=status),
            value,
            req,
            subs,
            max_render_bytes,
            ctx_kind,
        )


struct SyncMutJsonWritableExceptionView[
    T: MerJsonWritable,
    F: def(mut MerRequest) thin -> T,
](Copyable, ImplicitlyCopyable, MerSyncCallableExceptionView, Movable):
    """Zero-sized adapter binding a mutable sync `def(mut MerRequest) -> T` exception view
    rendered through `JsonWritableRenderer[T]` preserving `err`'s HTTP status code and firing `BeforeRender`.
    """

    def __init__(out self):
        pass

    @staticmethod
    def handle_exception_sync[
        E: Movable & Deinitable, R: HasMemory & Deinitable
    ](
        mut req: MerRequest,
        var err: MerError[E],
        max_render_bytes: Int,
        subs: MerSubscriberRegistry,
    ) -> Effect[MerResponse, MerError[E], R]:
        var status = err.to_http_error().status_code
        _ = err^
        var value = Self.F(req)
        var ctx_kind = req.context_type_name.copy()
        return render_to_response_effect[JsonWritableRenderer[Self.T], E, R](
            JsonWritableRenderer[Self.T](status_code=status),
            value,
            req,
            subs,
            max_render_bytes,
            ctx_kind,
        )


# ---------------------------------------------------------------------------
# 4. Callable Lifecycle Subscriber Traits & Zero-Sized Adapters (All 6 Events)
# ---------------------------------------------------------------------------


trait MerBeforeRenderCallable:
    """Zero-vtable `comptime` trait for `EVENT_BEFORE_RENDER` subscribers."""

    @staticmethod
    def fire(mut ev: BeforeRenderEvent):
        ...


struct BeforeRenderBinding[F: def(mut BeforeRenderEvent) thin -> None](
    Copyable,
    ImplicitlyCopyable,
    MerBeforeRenderCallable,
    MerBeforeRenderSubscriber,
    Movable,
):
    """Zero-sized adapter binding a `BeforeRenderSubscriberFn` function."""

    def __init__(out self):
        pass

    @staticmethod
    def fire(mut ev: BeforeRenderEvent):
        Self.F(ev)

    @staticmethod
    def subscriber_fn() -> BeforeRenderSubscriberFn:
        return Self.F


# ---------------------------------------------------------------------------
# 5. Callable WebSocket View Trait & Zero-Sized Adapters (Linear Typestate)
# ---------------------------------------------------------------------------


trait MerCallableWsView:
    """Zero-vtable `comptime` trait for linear WebSocket route views."""

    comptime Err: Movable & Deinitable
    comptime Env: HasAsgiRequest & Deinitable

    @staticmethod
    def invoke_ws(
        mut req: MerRequest,
        mut env: Self.Env,
        var session: MerWebSocketSession[WsPhase.connecting],
    ) -> Effect[NoneType, MerError[Self.Err], Self.Env]:
        ...


struct WsViewBinding[
    E: Movable & Deinitable,
    R: HasAsgiRequest & Deinitable,
    F: MerWsHandler[E, R],
](Copyable, ImplicitlyCopyable, MerCallableWsView, Movable):
    """Zero-sized adapter binding a linear request-first `MerWsHandler[E, R]` function."""

    comptime Err = Self.E
    comptime Env = Self.R

    def __init__(out self):
        pass

    @staticmethod
    def invoke_ws(
        mut req: MerRequest,
        mut env: Self.Env,
        var session: MerWebSocketSession[WsPhase.connecting],
    ) -> Effect[NoneType, MerError[Self.Err], Self.Env]:
        _ = env
        var c: EffectConstruction[MerError[Self.Err], Self.Env]
        try:
            c = req.effect_construction[Self.Err, Self.Env]()
        except mem_err:
            session^.abort()
            return Effect[NoneType, MerError[Self.Err], Self.Env].refused(
                mem_err^, _mer_on_memory[Self.Err]
            )
        var closed_eff = Self.F(req, session^)
        return retire_ws_session[Self.Err, Self.Env](closed_eff^, c)


struct WsEnvViewBinding[
    E: Movable & Deinitable,
    R: HasAsgiRequest & HasMerRequest & Deinitable,
    F: MerEnvWsHandler[E, R],
](Copyable, ImplicitlyCopyable, MerCallableWsView, Movable):
    """Zero-sized adapter binding a linear env-first `MerEnvWsHandler[E, R]` function."""

    comptime Err = Self.E
    comptime Env = Self.R

    def __init__(out self):
        pass

    @staticmethod
    def invoke_ws(
        mut req: MerRequest,
        mut env: Self.Env,
        var session: MerWebSocketSession[WsPhase.connecting],
    ) -> Effect[NoneType, MerError[Self.Err], Self.Env]:
        var c: EffectConstruction[MerError[Self.Err], Self.Env]
        try:
            c = req.effect_construction[Self.Err, Self.Env]()
        except mem_err:
            session^.abort()
            return Effect[NoneType, MerError[Self.Err], Self.Env].refused(
                mem_err^, _mer_on_memory[Self.Err]
            )
        var closed_eff = Self.F(env, session^)
        return retire_ws_session[Self.Err, Self.Env](closed_eff^, c)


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
