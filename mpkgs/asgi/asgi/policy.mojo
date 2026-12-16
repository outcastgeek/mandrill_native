"""Terminal Exit[NoneType, E] & error policy mirroring crates/effect_server::ServerPolicy."""

from effect import Effect, EffectConstruction, Exit, HasMemory
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from .config import HostPolicy
from .errors import AsgiError
from .types import AsgiScope


@fieldwise_init
struct AsgiPolicy[E: Movable & Deinitable, R: HasMemory & Deinitable](
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    """Explicit terminal and error policy preserving raw `Exit[NoneType, E]` fidelity.

    - `native_error`: lifts `AsgiError` into consumer's `E`.
    - `on_error`: invoked ONCE for expected `E` when the response head is uncommitted
      (never recursively if `on_error` itself fails).
    - `Defect`: NEVER invokes `on_error`; sends default HTTP 500 (if uncommitted and
      `host.send_default_500_on_defect`) or WebSocket close 1011.
    - `Interrupted`: closes cleanly without invoking `on_error`.
    - `Refused`: sends default HTTP 503 (if uncommitted and `host.send_default_503_on_refusal`).
    - `on_exit`: optional infallible terminal observer receiving the exact raw
      `Exit[NoneType, E]` (including `Finalization[E]` cleanup custody) and `AsgiScope`.
    """

    var host: HostPolicy
    var native_error: def(AsgiError) thin -> Self.E
    var on_error: def(
        var Self.E, EffectConstruction[Self.E, Self.R]
    ) thin -> Effect[NoneType, Self.E, Self.R]
    var on_exit: Optional[
        def(var Exit[NoneType, Self.E], AsgiScope) thin -> None
    ]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()
        require_owned_capture[Self.R]()
