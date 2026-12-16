"""Pyramid Tween sentinels (`INGRESS`, `EXCVIEW`, `MAIN`), canonical zero-vtable `thin`
tween function type (`MerTweenFn`), runtime/introspection descriptor (`TweenSpec`), and
pass-through `identity_tween` for `@mpkgs/mer` (`mer.tweens.tween`).

Mirrors Pyramid `2.2.dev0` (`pyramid.tweens` & `pyramid.config.tweens`) while compiling
every tween chain into monomorphized `thin` function calls with zero vtables and zero
heap closures.
"""

from effect import Effect, HasMemory
from effect.core.capture import UnsafeAuditedCapture
from ..config import (
    TWEEN_EXCVIEW,
    TWEEN_INGRESS,
    TWEEN_MAIN,
    TweenIntrospectable,
)
from ..http import MerError, MerRequest, MerResponse
from ..views import MerHandler


# ---------------------------------------------------------------------------
# 1. Canonical Pyramid Tween Sentinel Anchors
# ---------------------------------------------------------------------------

comptime INGRESS: StaticString = TWEEN_INGRESS
comptime EXCVIEW: StaticString = TWEEN_EXCVIEW
comptime MAIN: StaticString = TWEEN_MAIN


# ---------------------------------------------------------------------------
# 2. Canonical Zero-Vtable `thin` Tween Function Type
# ---------------------------------------------------------------------------

comptime MerTweenFn[E: Movable & Deinitable, R: HasMemory & Deinitable] = def(
    mut MerRequest[R], MerHandler[E, R]
) thin -> Effect[MerResponse, MerError[E], R]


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
    E: Movable & Deinitable, R: HasMemory & Deinitable
](mut req: MerRequest[R], next: MerHandler[E, R]) -> Effect[
    MerResponse, MerError[E], R
]:
    """Pass-through Pyramid tween delegating directly to `next(req)` with zero overhead.
    """
    return next(req)
