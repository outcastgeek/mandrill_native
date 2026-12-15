"""Zero-vtable `comptime` callable binding traits & zero-sized adapters for `@mpkgs/mer`
(`mer.views.bindings`).

Replaces phantom marker structs with real Mojo function bindings stored inside
`MerActionSpec.TargetType` and dispatched at `comptime` via `conforms_to(...)`:
- Views: `MerSyncCallableView`, `MerEffectCallableView`, `SyncReadView`, `SyncMutView`,
  `SyncReadStringView`, `SyncMutStringView`, `SyncRaisingView`, `EffectView`,
  `RenderedSyncView`.
- Tweens: `MerCallableTween`, `TweenBinding`.
- Exception / NotFound / Forbidden views: `MerCallableExceptionView`,
  `MerSyncCallableExceptionView`, `EffectExceptionView`, `EffectErrExceptionView`,
  `EffectHandlerExceptionView`, `SyncExceptionView`, `SyncMutExceptionView`.
- Subscribers: `MerBeforeRenderCallable`, `BeforeRenderBinding`.
- WebSocket views: `MerCallableWsView`, `WsViewBinding`.
- Static asset & locale bundle auto-dispatch sources: `MerStaticAssetSource`,
  `MerLocaleBundleSource`.

All traits follow Mojo 1.3's associated `comptime` type convention (`Env`, `Err`)
with zero vtables, zero heap closures, zero magic numbers, and zero silent clamps.
"""

from std.builtin.rebind import rebind
from effect import Effect, EffectConstruction, HasMemory
from asgi import (
    AsgiScope,
    HasAsgiPayloadMemory,
    HasAsgiRequest,
    WS_CONNECTING,
)
from effect_html import HtmlNode
from ..events import BeforeRenderEvent, MerSubscriberRegistry
from ..http import HttpError, MerError, MerRequest, MerResponse
from ..renderers import (
    HtmlRenderer,
    MerRenderer,
    ProblemJsonRenderer,
    StringRenderer,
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
                else:
                    comptime assert False, (
                        "RenderedSyncView: Renderer must conform to"
                        " Defaultable (or be StringRenderer,"
                        " ProblemJsonRenderer, or HtmlRenderer)"
                    )
            else:
                comptime assert False, (
                    "RenderedSyncView: Renderer must conform to Defaultable"
                    " (or be StringRenderer, ProblemJsonRenderer, or"
                    " HtmlRenderer)"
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
