"""Gateway runtime state and single-SharedSlot universal composable R (`GatewayEnv`)."""

from std.atomic import Atomic
from effect import (
    HasCancellation,
    MemoryError,
    PreparedMemory,
    RegionAllocator,
    RunCancellation,
    SharedSlot,
)
from effect.core.capture import UnsafeAuditedCapture
from asgi import (
    AsgiConnection,
    AsgiTokioRuntime,
    HasAsgiHostMemory,
    HasAsgiPayloadMemory,
    HasAsgiRequest,
    HasAsgiRequestBinding,
    HasTokioRuntime,
)


struct GatewayState(Movable, UnsafeAuditedCapture):
    var started: Atomic[Int64]
    var stopped: Atomic[Int64]
    var requests_served: Atomic[Int64]
    var on_error_hits: Atomic[Int64]

    @staticmethod
    def audit_capture():
        pass

    def __init__(out self):
        self.started = Atomic[Int64](0)
        self.stopped = Atomic[Int64](0)
        self.requests_served = Atomic[Int64](0)
        self.on_error_hits = Atomic[Int64](0)


struct GatewayServices(Movable, UnsafeAuditedCapture):
    """Immutable host-wide services bundle held behind ONE `SharedSlot[GatewayServices]`.

    Replaces 7 per-request handle clones (14 spinlocks) with 0 spinlocks on the 1-FFI
    sync fast path and 2 spinlocks (1 clone + 1 drop) on async/streaming requests.
    """

    var driver_mem: PreparedMemory
    var payload_mem: PreparedMemory
    var cleanup_mem: PreparedMemory
    var rust_alloc: RegionAllocator
    var payload_alloc: RegionAllocator
    var rt: AsgiTokioRuntime
    var state: SharedSlot[GatewayState]

    @staticmethod
    def audit_capture():
        pass

    def __init__(
        out self,
        var driver_mem: PreparedMemory,
        var payload_mem: PreparedMemory,
        var cleanup_mem: PreparedMemory,
        var rust_alloc: RegionAllocator,
        var payload_alloc: RegionAllocator,
        var rt: AsgiTokioRuntime,
        var state: SharedSlot[GatewayState],
    ):
        self.driver_mem = driver_mem^
        self.payload_mem = payload_mem^
        self.cleanup_mem = cleanup_mem^
        self.rust_alloc = rust_alloc^
        self.payload_alloc = payload_alloc^
        self.rt = rt^
        self.state = state^


struct GatewayEnv(
    HasAsgiHostMemory,
    HasAsgiPayloadMemory,
    HasAsgiRequest,
    HasAsgiRequestBinding,
    HasCancellation,
    HasTokioRuntime,
    UnsafeAuditedCapture,
):
    """Universal composable `R` bag shared across `with_host`, Lifespan, HTTP, and WebSocket.
    """

    comptime SharedServices = SharedSlot[GatewayServices]

    var services: SharedSlot[GatewayServices]
    var cancel: RunCancellation
    var conn: Optional[AsgiConnection]

    @staticmethod
    def audit_capture():
        pass

    def __init__(
        out self,
        var services: SharedSlot[GatewayServices],
        var cancel: RunCancellation,
        conn: Optional[AsgiConnection],
    ):
        self.services = services^
        self.cancel = cancel^
        self.conn = conn

    def memory(ref self) -> ref[self] PreparedMemory:
        return Pointer[PreparedMemory, origin_of(self)](
            unsafe_from_address=Int(
                Pointer(to=self.services.value().driver_mem)
            )
        )[]

    def asgi_driver_memory(ref self) -> ref[self] PreparedMemory:
        return Pointer[PreparedMemory, origin_of(self)](
            unsafe_from_address=Int(
                Pointer(to=self.services.value().driver_mem)
            )
        )[]

    def asgi_cleanup_memory(ref self) -> ref[self] PreparedMemory:
        return Pointer[PreparedMemory, origin_of(self)](
            unsafe_from_address=Int(
                Pointer(to=self.services.value().cleanup_mem)
            )
        )[]

    def rust_server_allocator(ref self) -> ref[self] RegionAllocator:
        return Pointer[RegionAllocator, origin_of(self)](
            unsafe_from_address=Int(
                Pointer(to=self.services.value().rust_alloc)
            )
        )[]

    def asgi_payload_allocator(ref self) -> ref[self] RegionAllocator:
        return Pointer[RegionAllocator, origin_of(self)](
            unsafe_from_address=Int(
                Pointer(to=self.services.value().payload_alloc)
            )
        )[]

    def payload_memory(ref self) -> ref[self] PreparedMemory:
        return Pointer[PreparedMemory, origin_of(self)](
            unsafe_from_address=Int(
                Pointer(to=self.services.value().payload_mem)
            )
        )[]

    def tokio_runtime(ref self) -> ref[self] AsgiTokioRuntime:
        return Pointer[AsgiTokioRuntime, origin_of(self)](
            unsafe_from_address=Int(Pointer(to=self.services.value().rt))
        )[]

    def state_slot(ref self) -> ref[self] SharedSlot[GatewayState]:
        return Pointer[SharedSlot[GatewayState], origin_of(self)](
            unsafe_from_address=Int(Pointer(to=self.services.value().state))
        )[]

    def cancellation(ref self) -> ref[self] RunCancellation:
        return self.cancel

    def asgi_connection(self) -> Optional[AsgiConnection]:
        return self.conn

    def snapshot_host_services(
        self,
    ) raises MemoryError -> SharedSlot[GatewayServices]:
        return self.services.try_clone()

    @staticmethod
    def bind_request(
        services: SharedSlot[GatewayServices],
        var connection: AsgiConnection,
        var cancel: RunCancellation,
    ) raises MemoryError -> Self:
        return Self(services.try_clone(), cancel^, connection)
