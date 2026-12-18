"""Zero-vtable, compile-time monomorphized higher-order `thin` view composition for
`@mpkgs/mer` (`mer.views.compose`).

Provides canonical `thin` function aliases (`MerHandler`, `MerTypedHandler`,
`MerViewMiddleware`, `MerBeforeHook`, `MerResponseTransform`) plus compile-time decorator
stacking (`view_with`, `view_with_1`..`view_with_4`, `ComposedView1`..`ComposedView4`,
`MerComposedView`, `pipe_views`, `wrap_before_response`, `wrap_after_response`,
`wrap_merge_response_draft`) that lower directly to inlined LLVM calls with zero vtables
and zero heap closures.
"""

from effect import Effect, EffectConstruction, HasMemory
from ..config import HasMerRequest
from ..http import MerError, MerRequest, MerResponse, MerResponseDraft
from ..http.response import _mer_on_memory


# ---------------------------------------------------------------------------
# 1. Canonical Zero-Vtable `thin` Handler & Middleware Function Types
# ---------------------------------------------------------------------------

comptime MerHandler[E: Movable & Deinitable, R: HasMemory & Deinitable] = def(
    mut MerRequest
) thin -> Effect[MerResponse, MerError[E], R]

comptime MerEnvHandler[
    E: Movable & Deinitable, R: HasMerRequest & Deinitable
] = def(mut R) thin -> Effect[MerResponse, MerError[E], R]

comptime MerEnvMiddleware[
    E: Movable & Deinitable, R: HasMerRequest & Deinitable
] = def(mut R, MerEnvHandler[E, R]) thin -> Effect[MerResponse, MerError[E], R]

comptime MerTypedHandler[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
] = def(mut MerRequest) thin -> Effect[A, MerError[E], R]

comptime MerViewMiddleware[
    E: Movable & Deinitable, R: HasMemory & Deinitable
] = def(mut MerRequest, MerHandler[E, R]) thin -> Effect[
    MerResponse, MerError[E], R
]

comptime MerBeforeHook = def(mut MerRequest) thin -> None

comptime MerResponseTransform = def(var MerResponse) thin -> MerResponse


def identity_view_middleware[
    E: Movable & Deinitable, R: HasMemory & Deinitable
](mut req: MerRequest, next: MerHandler[E, R]) -> Effect[
    MerResponse, MerError[E], R
]:
    """Pass-through identity middleware invoking `next(req)` directly."""
    return next(req)


# ---------------------------------------------------------------------------
# 2. Internal Thin Response Transform Adapters (`Effect.map_with_storage`)
# ---------------------------------------------------------------------------


def _apply_response_transform[
    Transform: MerResponseTransform
](cap: NoneType, var resp: MerResponse) -> MerResponse:
    _ = cap
    return Transform(resp^)


def _merge_draft_into_response(
    draft: MerResponseDraft, var resp: MerResponse
) -> MerResponse:
    return resp^.merge_draft(draft)


# ---------------------------------------------------------------------------
# 3. Compile-Time Higher-Order `thin` View Composition (`view_with_1..4`)
# ---------------------------------------------------------------------------


def view_with[
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    W1: MerViewMiddleware[E, R],
    Inner: MerHandler[E, R],
](mut req: MerRequest) -> Effect[MerResponse, MerError[E], R]:
    """Compose one `thin` view middleware `W1` around `Inner` (`W1(req, Inner)`).
    """
    return W1(req, Inner)


def view_with_1[
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    W1: MerViewMiddleware[E, R],
    Inner: MerHandler[E, R],
](mut req: MerRequest) -> Effect[MerResponse, MerError[E], R]:
    """Stack 1 `thin` view middleware around `Inner`: `W1(Inner)`."""
    return W1(req, Inner)


def view_with_2[
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    W1: MerViewMiddleware[E, R],
    W2: MerViewMiddleware[E, R],
    Inner: MerHandler[E, R],
](mut req: MerRequest) -> Effect[MerResponse, MerError[E], R]:
    """Stack 2 `thin` view middlewares around `Inner` (outermost-first): `W1(W2(Inner))`.
    """
    return W1(req, view_with_1[E, R, W2, Inner])


def view_with_3[
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    W1: MerViewMiddleware[E, R],
    W2: MerViewMiddleware[E, R],
    W3: MerViewMiddleware[E, R],
    Inner: MerHandler[E, R],
](mut req: MerRequest) -> Effect[MerResponse, MerError[E], R]:
    """Stack 3 `thin` view middlewares around `Inner` (outermost-first): `W1(W2(W3(Inner)))`.
    """
    return W1(req, view_with_2[E, R, W2, W3, Inner])


def view_with_4[
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    W1: MerViewMiddleware[E, R],
    W2: MerViewMiddleware[E, R],
    W3: MerViewMiddleware[E, R],
    W4: MerViewMiddleware[E, R],
    Inner: MerHandler[E, R],
](mut req: MerRequest) -> Effect[MerResponse, MerError[E], R]:
    """Stack 4 `thin` view middlewares around `Inner` (outermost-first): `W1(W2(W3(W4(Inner))))`.
    """
    return W1(req, view_with_3[E, R, W2, W3, W4, Inner])


# ---------------------------------------------------------------------------
# 4. Before-Request & After-Response Composable Thin Wrappers
# ---------------------------------------------------------------------------


def wrap_before_response[
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    Before: MerBeforeHook,
    Inner: MerHandler[E, R],
](mut req: MerRequest) -> Effect[MerResponse, MerError[E], R]:
    """Run `Before(req)` (e.g. staging `req.response` headers/cookies) before `Inner(req)`.
    """
    Before(req)
    return Inner(req)


def wrap_after_response[
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    Transform: MerResponseTransform,
    Inner: MerHandler[E, R],
](mut req: MerRequest) -> Effect[MerResponse, MerError[E], R]:
    """Run `Inner(req)` and transform its `MerResponse` via `Effect.map_with_storage`.
    """
    var c: EffectConstruction[MerError[E], R]
    try:
        c = req.effect_construction[E, R]()
    except mem_err:
        return Effect[MerResponse, MerError[E], R].refused(
            mem_err^, _mer_on_memory[E]
        )
    var eff = Inner(req)
    return eff^.map_with_storage[
        NoneType, MerResponse, _apply_response_transform[Transform]
    ](c, NoneType())


def wrap_after_response_captured[
    C: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    Transform: def(C, var MerResponse) thin -> MerResponse,
    Inner: MerHandler[E, R],
](mut req: MerRequest, var capture: C) -> Effect[
    MerResponse, MerError[E], R
]:
    """Run `Inner(req)` and transform its `MerResponse` with an owned regional `capture`.
    """
    var c: EffectConstruction[MerError[E], R]
    try:
        c = req.effect_construction[E, R]()
    except mem_err:
        _ = capture^
        return Effect[MerResponse, MerError[E], R].refused(
            mem_err^, _mer_on_memory[E]
        )
    var eff = Inner(req)
    return eff^.map_with_storage[C, MerResponse, Transform](c, capture^)


def wrap_merge_response_draft[
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    Inner: MerHandler[E, R],
](mut req: MerRequest) -> Effect[MerResponse, MerError[E], R]:
    """Run `Inner(req)` and merge any non-empty `req.response` draft onto its `MerResponse`.
    """
    var eff = Inner(req)
    if req.response.is_empty():
        return eff^
    var c: EffectConstruction[MerError[E], R]
    try:
        c = req.effect_construction[E, R]()
    except mem_err:
        _ = eff^
        return Effect[MerResponse, MerError[E], R].refused(
            mem_err^, _mer_on_memory[E]
        )
    var draft = req.response.copy()
    return eff^.map_with_storage[
        MerResponseDraft, MerResponse, _merge_draft_into_response
    ](c, draft^)


# ---------------------------------------------------------------------------
# 5. Zero-Sized Type-Level Composed View Wrappers (`ComposedView1..4`, `MerComposedView`)
# ---------------------------------------------------------------------------


struct ComposedView1[
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    W1: MerViewMiddleware[E, R],
    Inner: MerHandler[E, R],
](Copyable, ImplicitlyCopyable, Movable):
    """Zero-vtable type-level wrapper for 1 stacked view middleware (`W1(Inner)`).
    """

    comptime Handler: MerHandler[Self.E, Self.R] = view_with_1[
        Self.E, Self.R, Self.W1, Self.Inner
    ]

    def __init__(out self):
        pass

    @staticmethod
    def call(
        mut req: MerRequest,
    ) -> Effect[MerResponse, MerError[Self.E], Self.R]:
        return Self.W1(req, Self.Inner)


struct ComposedView2[
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    W1: MerViewMiddleware[E, R],
    W2: MerViewMiddleware[E, R],
    Inner: MerHandler[E, R],
](Copyable, ImplicitlyCopyable, Movable):
    """Zero-vtable type-level wrapper for 2 stacked view middlewares (`W1(W2(Inner))`).
    """

    comptime Handler: MerHandler[Self.E, Self.R] = view_with_2[
        Self.E, Self.R, Self.W1, Self.W2, Self.Inner
    ]

    def __init__(out self):
        pass

    @staticmethod
    def call(
        mut req: MerRequest,
    ) -> Effect[MerResponse, MerError[Self.E], Self.R]:
        return Self.W1(req, view_with_1[Self.E, Self.R, Self.W2, Self.Inner])


struct ComposedView3[
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    W1: MerViewMiddleware[E, R],
    W2: MerViewMiddleware[E, R],
    W3: MerViewMiddleware[E, R],
    Inner: MerHandler[E, R],
](Copyable, ImplicitlyCopyable, Movable):
    """Zero-vtable type-level wrapper for 3 stacked view middlewares (`W1(W2(W3(Inner)))`).
    """

    comptime Handler: MerHandler[Self.E, Self.R] = view_with_3[
        Self.E, Self.R, Self.W1, Self.W2, Self.W3, Self.Inner
    ]

    def __init__(out self):
        pass

    @staticmethod
    def call(
        mut req: MerRequest,
    ) -> Effect[MerResponse, MerError[Self.E], Self.R]:
        return Self.W1(
            req, view_with_2[Self.E, Self.R, Self.W2, Self.W3, Self.Inner]
        )


struct ComposedView4[
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    W1: MerViewMiddleware[E, R],
    W2: MerViewMiddleware[E, R],
    W3: MerViewMiddleware[E, R],
    W4: MerViewMiddleware[E, R],
    Inner: MerHandler[E, R],
](Copyable, ImplicitlyCopyable, Movable):
    """Zero-vtable type-level wrapper for 4 stacked view middlewares (`W1(W2(W3(W4(Inner))))`).
    """

    comptime Handler: MerHandler[Self.E, Self.R] = view_with_4[
        Self.E, Self.R, Self.W1, Self.W2, Self.W3, Self.W4, Self.Inner
    ]

    def __init__(out self):
        pass

    @staticmethod
    def call(
        mut req: MerRequest,
    ) -> Effect[MerResponse, MerError[Self.E], Self.R]:
        return Self.W1(
            req,
            view_with_3[Self.E, Self.R, Self.W2, Self.W3, Self.W4, Self.Inner],
        )


struct MerComposedView[
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    HandlerFn: MerHandler[E, R],
](Copyable, ImplicitlyCopyable, Movable):
    """Arbitrary-depth zero-vtable compile-time view pipeline builder.

    Chain `.wrap[W]()`, `.before[Hook]()`, `.after[Transform]()`, and `.merge_draft()`
    at compile time, then invoke `.call(req)` or extract `Self.Handler` as a `thin` function.
    """

    comptime Handler: MerHandler[Self.E, Self.R] = Self.HandlerFn

    def __init__(out self):
        pass

    @staticmethod
    def call(
        mut req: MerRequest,
    ) -> Effect[MerResponse, MerError[Self.E], Self.R]:
        return Self.HandlerFn(req)

    def wrap[
        W: MerViewMiddleware[Self.E, Self.R]
    ](self) -> MerComposedView[
        Self.E,
        Self.R,
        view_with_1[Self.E, Self.R, W, Self.HandlerFn],
    ]:
        """Wrap the current pipeline in an outer `thin` middleware `W`."""
        return MerComposedView[
            Self.E,
            Self.R,
            view_with_1[Self.E, Self.R, W, Self.HandlerFn],
        ]()

    def before[
        Hook: MerBeforeHook
    ](self) -> MerComposedView[
        Self.E,
        Self.R,
        wrap_before_response[Self.E, Self.R, Hook, Self.HandlerFn],
    ]:
        """Prepend a `thin` pre-request hook mutating `req` / `req.response` before invoking the view.
        """
        return MerComposedView[
            Self.E,
            Self.R,
            wrap_before_response[Self.E, Self.R, Hook, Self.HandlerFn],
        ]()

    def after[
        Transform: MerResponseTransform
    ](self) -> MerComposedView[
        Self.E,
        Self.R,
        wrap_after_response[Self.E, Self.R, Transform, Self.HandlerFn],
    ]:
        """Append a `thin` post-response transform mapped over the view's `Effect`.
        """
        return MerComposedView[
            Self.E,
            Self.R,
            wrap_after_response[Self.E, Self.R, Transform, Self.HandlerFn],
        ]()

    def merge_draft(
        self,
    ) -> MerComposedView[
        Self.E,
        Self.R,
        wrap_merge_response_draft[Self.E, Self.R, Self.HandlerFn],
    ]:
        """Merge staged `req.response` draft fields onto the returned `MerResponse`.
        """
        return MerComposedView[
            Self.E,
            Self.R,
            wrap_merge_response_draft[Self.E, Self.R, Self.HandlerFn],
        ]()


def pipe_views[
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    Inner: MerHandler[E, R],
]() -> MerComposedView[E, R, Inner]:
    """Start a fluent compile-time `MerComposedView` pipeline around `Inner`."""
    return MerComposedView[E, R, Inner]()
