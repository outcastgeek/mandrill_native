"""Pyramid Tween sentinels (`INGRESS`, `EXCVIEW`, `MAIN`), env-first lazy `MerTweenFn`,
`MerTweenFactory`, `invoke_subrequest`, runtime/introspection `TweenSpec`, and
pass-through `identity_tween` for `@mpkgs/mer` (`mer.tweens.tween`).

Mirrors Pyramid `2.2.dev0` (`pyramid.tweens` & `pyramid.config.tweens`) while compiling
every tween chain into monomorphized `thin` function calls with zero vtables and zero
heap closures:
- Tweens receive `(mut env: R, next: MerEnvHandler[E, R])` where `next` is an 8-byte
  `thin` function pointer that can be stored inside `flat_map` captures for true lazy
  async gating (calling `next(env)` ONLY after async admission/auth/tx begin succeeds!).
- `invoke_subrequest` swaps `MerRequestState` cleanly inside `ensuring_with_storage`,
  draining subrequest finished callbacks and restoring the parent request on EVERY exit.
"""

from effect import (
    Defect,
    Effect,
    EffectConstruction,
    FailureReason,
    HasMemory,
    LibraryDefect,
    Outcome,
    PendingOperation,
    PrimaryOutcome,
    RunContext,
)
from effect.core.capture import UnsafeAuditedCapture
from effect.scope.finalization import ensuring_with_storage
from ..config import (
    HasMerRequest,
    TWEEN_EXCVIEW,
    TWEEN_INGRESS,
    TWEEN_MAIN,
    TweenIntrospectable,
    env_effect_construction,
)
from ..http import MerError, MerRequest, MerResponse
from ..http.response import _mer_on_memory
from ..views import (
    MerCallableTween,
    MerEnvHandler,
    MerTweenFactory,
    TweenBinding,
)


# ---------------------------------------------------------------------------
# 1. Canonical Pyramid Tween Sentinel Anchors
# ---------------------------------------------------------------------------

comptime INGRESS: StaticString = TWEEN_INGRESS
comptime EXCVIEW: StaticString = TWEEN_EXCVIEW
comptime MAIN: StaticString = TWEEN_MAIN


# ---------------------------------------------------------------------------
# 2. Canonical Zero-Vtable Lazy Env-First `thin` Tween Function Type
# ---------------------------------------------------------------------------

comptime MerTweenFn[
    E: Movable & Deinitable, R: HasMerRequest & Deinitable
] = def(mut R, MerEnvHandler[E, R]) thin -> Effect[MerResponse, MerError[E], R]


# ---------------------------------------------------------------------------
# 3. Runtime & Introspection Tween Descriptor (`TweenSpec`)
# ---------------------------------------------------------------------------


struct TweenSpec(Copyable, Equatable, Movable, UnsafeAuditedCapture, Writable):
    """Runtime & introspection descriptor for a configured Pyramid tween.

    Carries the tween's canonical `name` plus its optional comma-separated `over_anchor`
    (runs closer to `INGRESS` than target) and `under_anchor` (runs closer to `MAIN`
    than target) ordering constraints.
    """

    var name: String
    var over_anchor: String
    var under_anchor: String

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        name: String,
        over_anchor: String = String(""),
        under_anchor: String = String(""),
    ):
        self.name = name.copy()
        self.over_anchor = over_anchor.copy()
        self.under_anchor = under_anchor.copy()

    def __init__(out self, *, copy: Self):
        self.name = copy.name.copy()
        self.over_anchor = copy.over_anchor.copy()
        self.under_anchor = copy.under_anchor.copy()

    @staticmethod
    def from_static(
        name: StaticString,
        over_anchor: StaticString = StaticString(""),
        under_anchor: StaticString = StaticString(""),
    ) -> Self:
        """Construct a `TweenSpec` directly from compile-time `StaticString` anchors.
        """
        return Self(String(name), String(over_anchor), String(under_anchor))

    @staticmethod
    def from_introspectable(intr: TweenIntrospectable) -> Self:
        """Convert a `MerIntrospector` `TweenIntrospectable` into a `TweenSpec`.
        """
        return Self(intr.name, intr.over_anchor, intr.under_anchor)

    def has_over_anchor(self) -> Bool:
        return self.over_anchor.byte_length() > 0

    def has_under_anchor(self) -> Bool:
        return self.under_anchor.byte_length() > 0

    def is_over_excview(self) -> Bool:
        return self.over_anchor == String(EXCVIEW)

    def is_under_excview(self) -> Bool:
        return self.under_anchor == String(EXCVIEW)

    def __eq__(self, other: Self) -> Bool:
        return (
            self.name == other.name
            and self.over_anchor == other.over_anchor
            and self.under_anchor == other.under_anchor
        )

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "TweenSpec(name=",
            self.name,
            ", over=",
            self.over_anchor,
            ", under=",
            self.under_anchor,
            ")",
        )

    def write_repr_to(self, mut writer: Some[Writer]):
        self.write_to(writer)


# ---------------------------------------------------------------------------
# 4. Pass-Through Identity Tween (`identity_tween`)
# ---------------------------------------------------------------------------


def identity_tween[
    E: Movable & Deinitable, R: HasMerRequest & Deinitable
](mut env: R, next: MerEnvHandler[E, R]) -> Effect[MerResponse, MerError[E], R]:
    """Pass-through Pyramid tween delegating directly to `next(env)` with zero overhead.
    """
    return next(env)


# ---------------------------------------------------------------------------
# 5. Scoped Pyramid Subrequest Execution (`invoke_subrequest`)
# ---------------------------------------------------------------------------


struct _SubrequestPopOp[UserE: Movable & Deinitable](
    Movable, PendingOperation, UnsafeAuditedCapture
):
    """Zero-allocation immediate cleanup op confirming `pop_subrequest` ran cleanly."""

    comptime A = NoneType
    comptime E = FailureReason[MerError[Self.UserE]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self):
        pass

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        _ = context
        return Outcome[Self.A, Self.E].success(NoneType())

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))


def _make_subrequest_pop_op[
    E: Movable & Deinitable, R: HasMerRequest & Deinitable
](
    cap: NoneType,
    primary: PrimaryOutcome[MerError[E]],
    mut env: R,
) raises FailureReason[MerError[E]] -> _SubrequestPopOp[E]:
    _ = cap
    _ = primary
    env.pop_subrequest()
    return _SubrequestPopOp[E]()


def _make_finish_request_op[
    E: Movable & Deinitable, R: HasMerRequest & Deinitable
](
    cap: NoneType,
    primary: PrimaryOutcome[MerError[E]],
    mut env: R,
) raises FailureReason[MerError[E]] -> _SubrequestPopOp[E]:
    _ = cap
    _ = primary
    env.finish_active_request()
    return _SubrequestPopOp[E]()


def wrap_request_lifecycle_ensuring[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMerRequest & Deinitable,
](
    construction: EffectConstruction[MerError[E], R],
    var body: Effect[A, MerError[E], R],
) -> Effect[A, MerError[E], R]:
    """Guarantee unconditional FIFO `finished_callbacks` drainage and `MerRequestState`
    slot release on EVERY exit path (success, expected error, interruption, defect, refusal).
    """
    return ensuring_with_storage[
        NoneType,
        A,
        MerError[E],
        R,
        _SubrequestPopOp[E],
        _make_finish_request_op[E, R],
    ](construction, body^, NoneType())


def invoke_subrequest[
    E: Movable & Deinitable,
    R: HasMerRequest & Deinitable,
    TargetHandler: MerEnvHandler[E, R],
](
    mut env: R,
    var sub_req: MerRequest,
) -> Effect[MerResponse, MerError[E], R]:
    """Execute a Pyramid subrequest against `TargetHandler` inside an isolated `MerRequestState`.

    - Pushes the active parent request lease onto `env._parent_requests` and binds `sub_req`.
    - Wraps execution in `ensuring_with_storage` so subrequest `finished_callbacks` always
      drain FIFO, its `SlotLease` is returned to `control_mem` (0 leaked bytes), and the
      parent request is restored deterministically on success, error, interruption, or defect.
    """
    var c: EffectConstruction[MerError[E], R]
    try:
        c = env_effect_construction[E, R](env)
        env.push_subrequest(sub_req^)
    except mem_err:
        return Effect[MerResponse, MerError[E], R].refused(
            mem_err^, _mer_on_memory[E]
        )
    var body = TargetHandler(env)
    return ensuring_with_storage[
        NoneType,
        MerResponse,
        MerError[E],
        R,
        _SubrequestPopOp[E],
        _make_subrequest_pop_op[E, R],
    ](c, body^, NoneType())
