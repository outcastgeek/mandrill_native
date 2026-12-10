"""Inert reusable AsgiServer[E, R] descriptor with non-blocking with_host & run Effects."""

from std.ffi import c_size_t
from effect import (
    Effect,
    EffectConstruction,
    HasCancellation,
    MemoryError,
    ensuring,
)
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from .capabilities import (
    HasAsgiHostMemory,
    HasAsgiRequest,
    HasAsgiRequestBinding,
)
from .config import AsgiHostCapacities
from .driver import make_fast_sync_addr
from .errors import AsgiError
from .ffi import CAsgiQuickReply
from .host_ops import (
    _HostStartCapture,
    _HostStartOp,
    _LiveHostLease,
    _host_drain_effect,
    _make_host_start_op,
    asgi_wait_for_shutdown,
)
from .policy import AsgiPolicy
from .runtime import HasTokioRuntime
from .types import AsgiExtensions, AsgiHost, AsgiScope


@fieldwise_init
struct _UseHostCapture[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasCancellation
    & HasTokioRuntime
    & HasAsgiHostMemory
    & HasAsgiRequest
    & HasAsgiRequestBinding
    & Deinitable,
    use_host: def(AsgiHost, EffectConstruction[E, R]) thin -> Effect[A, E, R],
    on_memory: def(MemoryError) thin -> E,
](Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture):
    var native_error: def(AsgiError) thin -> Self.E

    @staticmethod
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()
        require_owned_capture[Self.R]()


def _enter_use_host[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasCancellation
    & HasTokioRuntime
    & HasAsgiHostMemory
    & HasAsgiRequest
    & HasAsgiRequestBinding
    & Deinitable,
    use_host: def(AsgiHost, EffectConstruction[E, R]) thin -> Effect[A, E, R],
    on_memory: def(MemoryError) thin -> E,
](
    cap: _UseHostCapture[A, E, R, use_host, on_memory],
    var lease: _LiveHostLease[E, R],
    mut env: R,
) -> Effect[A, E, R]:
    var construction: EffectConstruction[E, R]
    try:
        construction = EffectConstruction[E, R](
            env.asgi_driver_memory().try_clone(), on_memory
        )
    except err:
        return Effect[A, E, R].refused(err^, on_memory)
    var host = lease.host()
    var body = use_host(host, construction)
    var cleanup = _host_drain_effect[E, R](
        construction, lease^, cap.native_error
    )
    return ensuring[A, E, R, on_memory](body^, cleanup^, construction.memory())


def _run_until_cancelled[
    E: Movable & Deinitable,
    R: HasCancellation
    & HasTokioRuntime
    & HasAsgiHostMemory
    & HasAsgiRequest
    & HasAsgiRequestBinding
    & Deinitable,
](host: AsgiHost, construction: EffectConstruction[E, R]) -> Effect[
    NoneType, E, R
]:
    return asgi_wait_for_shutdown[E, R](construction)


struct AsgiServer[
    E: Movable & Deinitable,
    R: HasCancellation
    & HasTokioRuntime
    & HasAsgiHostMemory
    & HasAsgiRequest
    & HasAsgiRequestBinding
    & Deinitable,
](Movable, UnsafeAuditedCapture):
    """Inert, reusable ASGI 3.0 server description parameterized by universal `[E, R]`.

    Constructing `AsgiServer` performs ZERO I/O, spawns ZERO threads, and allocates
    ZERO hidden memory. Calling `with_host` or `run` returns a lazy `Effect[..., E, R]`
    whose C-ABI `AsgiAppVTable` is monomorphized automatically at compile time.
    """

    var bind_address: String
    var root_path: String
    var capacities: AsgiHostCapacities
    var policy: AsgiPolicy[Self.E, Self.R]
    var application: Effect[NoneType, Self.E, Self.R]
    var extensions: Optional[AsgiExtensions]
    var fast_sync_addr: c_size_t

    @staticmethod
    def audit_capture():
        require_owned_capture[Self.E]()
        require_owned_capture[Self.R]()

    def __init__(
        out self,
        bind_address: String,
        capacities: AsgiHostCapacities,
        policy: AsgiPolicy[Self.E, Self.R],
        var application: Effect[NoneType, Self.E, Self.R],
        var extensions: Optional[AsgiExtensions] = None,
        root_path: String = String(""),
        fast_sync_addr: c_size_t = c_size_t(0),
    ):
        self.bind_address = bind_address.copy()
        self.root_path = root_path.copy()
        self.capacities = capacities
        self.policy = policy
        self.application = application^
        self.extensions = extensions^
        self.fast_sync_addr = fast_sync_addr

    def with_extensions(deinit self, var extensions: AsgiExtensions) -> Self:
        """Attach Rust `AsgiExtensionHook`s without modifying `mpkgs/asgi` or `crates/*`.
        """
        return Self(
            self.bind_address.copy(),
            self.capacities,
            self.policy,
            self.application^,
            extensions^,
            self.root_path.copy(),
            self.fast_sync_addr,
        )

    def with_root_path(deinit self, root_path: String) -> Self:
        """Configure ASGI 3.0 `scope["root_path"]` projected into every HTTP/WebSocket scope.
        """
        return Self(
            self.bind_address.copy(),
            self.capacities,
            self.policy,
            self.application^,
            self.extensions^,
            root_path.copy(),
            self.fast_sync_addr,
        )

    def with_fast_sync[
        fast_sync_fn: def(
            AsgiScope, Self.R.SharedServices, mut CAsgiQuickReply
        ) thin -> Int32
    ](deinit self) -> Self:
        """Attach a comptime-monomorphized 1-FFI synchronous fast-path handler for single-shot HTTP replies.

        Requests handled by `fast_sync_fn` returning `ASGI_DONE_QUICK_REPLY` settle in 1 FFI crossing
        with zero `BlockingSpinLock` acquisitions and zero bridge heap allocations; returning `ASGI_PENDING`
        falls through seamlessly into the full `Effect[NoneType, E, R]` application.
        """
        return Self(
            self.bind_address.copy(),
            self.capacities,
            self.policy,
            self.application^,
            self.extensions^,
            self.root_path.copy(),
            make_fast_sync_addr[Self.E, Self.R, fast_sync_fn](),
        )

    def with_host[
        A: Movable & Deinitable,
        use_host: def(
            AsgiHost, EffectConstruction[Self.E, Self.R]
        ) thin -> Effect[A, Self.E, Self.R],
        on_memory: def(MemoryError) thin -> Self.E,
    ](
        deinit self,
        construction: EffectConstruction[Self.E, Self.R],
    ) -> Effect[
        A, Self.E, Self.R
    ]:
        """Acquire Lifespan startup + TCP listener, execute `use_host`, then drain & shut down.

        Protected finalization (`ensuring`) guarantees graceful drain, `lifespan.shutdown`,
        and full `R` segment reclamation on success, expected failure, defect, or cancellation.
        """
        var native_error = self.policy.native_error
        var acquire = Effect[
            _LiveHostLease[Self.E, Self.R], Self.E, Self.R
        ].pending_reason_with_storage[
            _HostStartCapture[Self.E, Self.R],
            _HostStartOp[Self.E, Self.R],
            _make_host_start_op[Self.E, Self.R],
        ](
            construction,
            _HostStartCapture[Self.E, Self.R](
                self.bind_address.copy(),
                self.root_path.copy(),
                self.capacities,
                self.policy,
                self.application^,
                self.extensions^,
                self.fast_sync_addr,
                on_memory,
            ),
        )
        return acquire^.flat_map_with_storage[
            _UseHostCapture[A, Self.E, Self.R, use_host, on_memory],
            A,
            _enter_use_host[A, Self.E, Self.R, use_host, on_memory],
        ](
            construction,
            _UseHostCapture[A, Self.E, Self.R, use_host, on_memory](
                native_error
            ),
        )

    def run[
        on_memory: def(MemoryError) thin -> Self.E,
    ](
        deinit self,
        construction: EffectConstruction[Self.E, Self.R],
    ) -> Effect[
        NoneType, Self.E, Self.R
    ]:
        """Run the ASGI 3.0 server at 0% idle CPU until OS signal or cancellation, then drain.
        """
        return self^.with_host[
            NoneType, _run_until_cancelled[Self.E, Self.R], on_memory
        ](construction)
