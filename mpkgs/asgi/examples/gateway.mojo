"""Consumer ASGI 3.0 Gateway owning ONE 512 MB root MemoryPlan (128 MB Rust + 384 MB Mojo).

Demonstrates:
  - Compile-time `MemoryBudgetBlueprint` proving disjoint non-aliasing segments & sub-partitions
  - Universal `Effect[A, E, R]` with composable `GatewayEnv` bag `R`
  - Compile-time `StaticRouteTable`, `StaticHeader`, `BodyStatus`, and linear typestate handles
  - Full-duplex HTTP streaming (`/echo`), HTTP trailers (`/trailers`), zero-copy Mojo `R` bytes
    (`/owned`), non-blocking Tokio blocking compute (`/cpu`), Tokio sleep (`/sleep`),
    `AsgiPolicy` raw Exit fidelity (`/error`, `/defect`), Extension Hooks (`/ext`),
    live per-segment memory telemetry (`/memory`), WebSocket duplex (`/ws`, `/ws-deny`),
    Lifespan startup/shutdown, and 0%-idle-CPU outer runner (`asgi.run_effect_exit`).

Usage:
  gateway [--bind 127.0.0.1:0] [--max-conns 64] [--max-reqs 32]
"""

from std.atomic import Atomic
from std.collections import Array
from std.ffi import c_size_t
from std.sys import argv
from effect import (
    Defect,
    Effect,
    EffectConstruction,
    Exit,
    FailureReason,
    HasCancellation,
    MemoryError,
    MemoryPlan,
    Outcome,
    Partition,
    PreparedMemory,
    RegionAllocator,
    RegionKey,
    RunCancellation,
    SharedSlot,
)
from effect.core.capture import UnsafeAuditedCapture
from asgi import (
    ASGI_PROTOCOL_HTTP1_AND_HTTP2,
    AsgiBytes,
    AsgiConnection,
    AsgiError,
    AsgiEvent,
    AsgiExtensions,
    AsgiHost,
    AsgiHostCapacities,
    AsgiPolicy,
    AsgiRustSegmentBudget,
    AsgiScope,
    AsgiServer,
    AsgiTokioConfig,
    AsgiTokioRuntime,
    HasAsgiHostMemory,
    HasAsgiPayloadMemory,
    HasAsgiRequest,
    HasAsgiRequestBinding,
    HasTokioRuntime,
    HeaderBuf,
    HostPolicy,
    HttpResponseHandle,
    LIFESPAN_DONE,
    LIFESPAN_RUNNING,
    LifespanHandle,
    MemoryBudgetBlueprint,
    ProtocolSpec,
    RouteEntry,
    StaticRouteTable,
    asgi_deny_ws,
    asgi_echo_http,
    asgi_echo_ws,
    asgi_receive,
    asgi_send_http_complete,
    asgi_tokio_blocking,
    asgi_tokio_sleep,
    asgi_wait_for_shutdown,
    assert_c_abi_layouts,
    query_rust_demand,
    run_effect_exit,
)


# ---------------------------------------------------------------------------
# 1. Consumer-Owned Dedicated Memory Segment Tags (512 MB root = 128 MB Rust + 384 MB Mojo)
# ---------------------------------------------------------------------------


struct RustServerSegment:
    pass


struct AsgiDriverSegment:
    pass


struct AsgiPayloadSegment:
    pass


struct AsgiCleanupSegment:
    pass


struct ComputeSegment:
    pass


struct AppDomainSegment:
    pass


comptime MB = 1024 * 1024
comptime ROOT_BUDGET_BYTES = 512 * MB
comptime RUST_SEGMENT_BYTES = 128 * MB
comptime DRIVER_SEGMENT_BYTES = 64 * MB
comptime PAYLOAD_SEGMENT_BYTES = 128 * MB
comptime CLEANUP_SEGMENT_BYTES = 32 * MB
comptime COMPUTE_SEGMENT_BYTES = 64 * MB
comptime APP_SEGMENT_BYTES = 64 * MB

# 7 physically disjoint sub-partitions strictly inside the dedicated 128 MB Rust segment:
comptime RUST_HOST_META_BYTES = 86 * MB
comptime RUST_TOKIO_BYTES = 4 * MB
comptime RUST_REQUESTS_BYTES = 12 * MB
comptime RUST_BODIES_BYTES = 12 * MB
comptime RUST_WEBSOCKET_BYTES = 4 * MB
comptime RUST_BRIDGE_BYTES = 4 * MB
comptime RUST_PROCESS_BYTES = 0

comptime GatewayBlueprint = MemoryBudgetBlueprint[
    ROOT_BUDGET_BYTES,
    64,
    RustServerSegment,
    RUST_SEGMENT_BYTES,
    AsgiDriverSegment,
    DRIVER_SEGMENT_BYTES,
    AsgiPayloadSegment,
    PAYLOAD_SEGMENT_BYTES,
    AsgiCleanupSegment,
    CLEANUP_SEGMENT_BYTES,
    ComputeSegment,
    COMPUTE_SEGMENT_BYTES,
    AppDomainSegment,
    APP_SEGMENT_BYTES,
]


# ---------------------------------------------------------------------------
# 2. Consumer Error & Universal Composable `R` Bag (`GatewayEnv`)
# ---------------------------------------------------------------------------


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
    comptime SharedServices = GatewayServices

    var driver_mem: PreparedMemory
    var payload_mem: PreparedMemory
    var cleanup_mem: PreparedMemory
    var rust_alloc: RegionAllocator
    var payload_alloc: RegionAllocator
    var rt: AsgiTokioRuntime
    var cancel: RunCancellation
    var conn: Optional[AsgiConnection]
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
        var cancel: RunCancellation,
        conn: Optional[AsgiConnection],
        var state: SharedSlot[GatewayState],
    ):
        self.driver_mem = driver_mem^
        self.payload_mem = payload_mem^
        self.cleanup_mem = cleanup_mem^
        self.rust_alloc = rust_alloc^
        self.payload_alloc = payload_alloc^
        self.rt = rt^
        self.cancel = cancel^
        self.conn = conn
        self.state = state^

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.driver_mem

    def asgi_driver_memory(ref self) -> ref[self] PreparedMemory:
        return self.driver_mem

    def asgi_cleanup_memory(ref self) -> ref[self] PreparedMemory:
        return self.cleanup_mem

    def rust_server_allocator(ref self) -> ref[self] RegionAllocator:
        return self.rust_alloc

    def asgi_payload_allocator(ref self) -> ref[self] RegionAllocator:
        return self.payload_alloc

    def tokio_runtime(ref self) -> ref[self] AsgiTokioRuntime:
        return self.rt

    def cancellation(ref self) -> ref[self] RunCancellation:
        return self.cancel

    def asgi_connection(self) -> Optional[AsgiConnection]:
        return self.conn

    def snapshot_host_services(self) raises MemoryError -> GatewayServices:
        return GatewayServices(
            self.driver_mem.try_clone(),
            self.payload_mem.try_clone(),
            self.cleanup_mem.try_clone(),
            self.rust_alloc.try_clone(),
            self.payload_alloc.try_clone(),
            self.rt.try_clone(),
            self.state.try_clone(),
        )

    @staticmethod
    def bind_request(
        services: GatewayServices,
        var connection: AsgiConnection,
        var cancel: RunCancellation,
    ) raises MemoryError -> Self:
        return Self(
            services.driver_mem.try_clone(),
            services.payload_mem.try_clone(),
            services.cleanup_mem.try_clone(),
            services.rust_alloc.try_clone(),
            services.payload_alloc.try_clone(),
            services.rt.try_clone(),
            cancel^,
            connection,
            services.state.try_clone(),
        )


def _on_mem(err: MemoryError) -> AsgiError:
    return AsgiError.from_memory(err)


def _id_err(err: AsgiError) -> AsgiError:
    return err


def _drop_http_done(
    cap: Int, var done: HttpResponseHandle[3, False, True]
) -> NoneType:
    return None


def _drop_lifespan_done(
    cap: Int, var done: LifespanHandle[LIFESPAN_DONE]
) -> NoneType:
    return None


# ---------------------------------------------------------------------------
# 3. Compile-Time Validated Static Route Table (zero hash maps, zero allocs)
# ---------------------------------------------------------------------------


comptime GATEWAY_ROUTES: Array[RouteEntry, 11] = [
    RouteEntry("GET", "/health", 1),
    RouteEntry("HEAD", "/health", 1),
    RouteEntry("POST", "/echo", 2),
    RouteEntry("POST", "/trailers", 3),
    RouteEntry("GET", "/owned", 4),
    RouteEntry("GET", "/cpu", 5),
    RouteEntry("GET", "/sleep", 6),
    RouteEntry("GET", "/error", 7),
    RouteEntry("GET", "/defect", 8),
    RouteEntry("GET", "/ext", 9),
    RouteEntry("GET", "/memory", 10),
]


def _cpu_compute_work(ctx: c_size_t) abi("C") -> Int32:
    """Deterministic CPU compute workload executed off the event loop."""
    var acc: UInt64 = 1469598103934665603
    for i in range(250_000):
        acc = (acc ^ UInt64(i)) * UInt64(1099511628211)
    return Int32(acc & UInt64(0x7FFFFFFF))


def _reply_with_owned_string(
    c: EffectConstruction[AsgiError, GatewayEnv],
    mut env: GatewayEnv,
    status: UInt16,
    content_type_json: Bool,
    text: String,
) -> Effect[NoneType, AsgiError, GatewayEnv]:
    try:
        var bytes = text.as_bytes()
        var owned = AsgiBytes.copy_from_bytes(
            env.asgi_payload_allocator(), bytes
        )
        var hdr = HeaderBuf()
        if content_type_json:
            _ = hdr.push_static["content-type", "application/json"]()
        else:
            _ = hdr.push_static["content-type", "text/plain"]()
        return asgi_send_http_complete[AsgiError, GatewayEnv](
            c, _id_err, status, hdr, owned^
        )
    except err:
        return Effect[NoneType, AsgiError, GatewayEnv].refused(err^, _on_mem)


def _after_cpu_compute(
    cap: Int, var checksum: Int32, mut env: GatewayEnv
) -> Effect[NoneType, AsgiError, GatewayEnv]:
    try:
        var c = EffectConstruction[AsgiError, GatewayEnv](
            env.memory().try_clone(), _on_mem
        )
        var msg = String("cpu=") + String(Int(checksum))
        return _reply_with_owned_string(c, env, UInt16(200), False, msg)
    except err:
        return Effect[NoneType, AsgiError, GatewayEnv].refused(err^, _on_mem)


def _after_sleep(
    cap: Int, var ignored: NoneType, mut env: GatewayEnv
) -> Effect[NoneType, AsgiError, GatewayEnv]:
    try:
        var c = EffectConstruction[AsgiError, GatewayEnv](
            env.memory().try_clone(), _on_mem
        )
        guard case .some(conn) = env.asgi_connection() else:
            return Effect[NoneType, AsgiError, GatewayEnv].succeed[_on_mem](
                NoneType(), c.memory()
            )
        return (
            HttpResponseHandle.begin(conn)
            .complete_static[200, "text/plain", AsgiError, GatewayEnv](
                c, _id_err, "slept"
            )
            .map_with_storage[Int, NoneType, _drop_http_done](c, 0)
        )
    except err:
        return Effect[NoneType, AsgiError, GatewayEnv].refused(err^, _on_mem)


def _defect_handler(cap: Int, mut env: GatewayEnv) -> Exit[NoneType, AsgiError]:
    return Exit[NoneType, AsgiError].failure(
        FailureReason[AsgiError].defected(Defect(500, "gateway test defect"))
    )


def _record_on_error(
    cap: Int, mut env: GatewayEnv
) -> Exit[NoneType, AsgiError]:
    _ = env.state._unsafe_mut_pointer()[].on_error_hits.fetch_add(1)
    return Exit[NoneType, AsgiError].success(None)


def _send_422(
    cap: Int, var ignored: NoneType, mut env: GatewayEnv
) -> Effect[NoneType, AsgiError, GatewayEnv]:
    try:
        var c = EffectConstruction[AsgiError, GatewayEnv](
            env.memory().try_clone(), _on_mem
        )
        guard case .some(conn) = env.asgi_connection() else:
            return Effect[NoneType, AsgiError, GatewayEnv].succeed[_on_mem](
                NoneType(), c.memory()
            )
        return (
            HttpResponseHandle.begin(conn)
            .complete_static[422, "text/plain", AsgiError, GatewayEnv](
                c, _id_err, "expected domain error"
            )
            .map_with_storage[Int, NoneType, _drop_http_done](c, 0)
        )
    except err:
        return Effect[NoneType, AsgiError, GatewayEnv].refused(err^, _on_mem)


def _policy_on_error(
    var err: AsgiError, c: EffectConstruction[AsgiError, GatewayEnv]
) -> Effect[NoneType, AsgiError, GatewayEnv]:
    return (
        Effect[NoneType, AsgiError, GatewayEnv]
        .leaf_reason_with_storage[Int, _record_on_error](c, 0)
        .flat_map_with_storage[Int, NoneType, _send_422](c, 0)
    )


# --- Lifespan handler ---


def _lifespan_take_and_finish(
    cap: Optional[LifespanHandle[LIFESPAN_RUNNING]],
    var ev: AsgiEvent,
    mut env: GatewayEnv,
) -> Effect[NoneType, AsgiError, GatewayEnv]:
    var c: EffectConstruction[AsgiError, GatewayEnv]
    try:
        c = EffectConstruction[AsgiError, GatewayEnv](
            env.memory().try_clone(), _on_mem
        )
    except err:
        return Effect[NoneType, AsgiError, GatewayEnv].refused(err^, _on_mem)
    var mut_cap = Pointer[
        Optional[LifespanHandle[LIFESPAN_RUNNING]], MutUntrackedOrigin
    ](unsafe_from_address=Int(Pointer(to=cap)))
    if mut_cap[] and ev.is_lifespan_shutdown():
        _ = env.state._unsafe_mut_pointer()[].stopped.fetch_add(1)
        var handle = mut_cap[].take()
        return handle^.shutdown_complete[AsgiError, GatewayEnv](
            c, _id_err
        ).map_with_storage[Int, NoneType, _drop_lifespan_done](c, 0)
    return Effect[NoneType, AsgiError, GatewayEnv].succeed[_on_mem](
        NoneType(), c.memory()
    )


def _lifespan_wait_shutdown(
    cap: Int,
    var running: LifespanHandle[LIFESPAN_RUNNING],
    mut env: GatewayEnv,
) -> Effect[NoneType, AsgiError, GatewayEnv]:
    try:
        var c = EffectConstruction[AsgiError, GatewayEnv](
            env.memory().try_clone(), _on_mem
        )
        return asgi_receive[AsgiError, GatewayEnv](
            c, _id_err
        ).flat_map_with_storage[
            Optional[LifespanHandle[LIFESPAN_RUNNING]],
            NoneType,
            _lifespan_take_and_finish,
        ](
            c, Optional(running^)
        )
    except err:
        return Effect[NoneType, AsgiError, GatewayEnv].refused(err^, _on_mem)


def _lifespan_on_startup(
    cap: Int, var ev: AsgiEvent, mut env: GatewayEnv
) -> Effect[NoneType, AsgiError, GatewayEnv]:
    var c: EffectConstruction[AsgiError, GatewayEnv]
    try:
        c = EffectConstruction[AsgiError, GatewayEnv](
            env.memory().try_clone(), _on_mem
        )
    except err:
        return Effect[NoneType, AsgiError, GatewayEnv].refused(err^, _on_mem)
    guard case .some(conn) = env.asgi_connection() else:
        return Effect[NoneType, AsgiError, GatewayEnv].succeed[_on_mem](
            NoneType(), c.memory()
        )
    if ev.is_lifespan_startup():
        _ = env.state._unsafe_mut_pointer()[].started.fetch_add(1)
        return (
            LifespanHandle.begin(conn)
            .startup_complete[AsgiError, GatewayEnv](c, _id_err)
            .flat_map_with_storage[Int, NoneType, _lifespan_wait_shutdown](c, 0)
        )
    return Effect[NoneType, AsgiError, GatewayEnv].succeed[_on_mem](
        NoneType(), c.memory()
    )


# --- Main ASGI 3.0 application Effect[NoneType, AsgiError, GatewayEnv] ---


def _gateway_dispatch(
    cap: Int, var ignored: NoneType, mut env: GatewayEnv
) -> Effect[NoneType, AsgiError, GatewayEnv]:
    var c: EffectConstruction[AsgiError, GatewayEnv]
    try:
        c = EffectConstruction[AsgiError, GatewayEnv](
            env.memory().try_clone(), _on_mem
        )
    except err:
        return Effect[NoneType, AsgiError, GatewayEnv].refused(err^, _on_mem)
    guard case .some(conn) = env.asgi_connection() else:
        return Effect[NoneType, AsgiError, GatewayEnv].succeed[_on_mem](
            NoneType(), c.memory()
        )
    var scope = conn.scope()

    if scope.is_lifespan():
        return asgi_receive[AsgiError, GatewayEnv](
            c, _id_err
        ).flat_map_with_storage[Int, NoneType, _lifespan_on_startup](c, 0)

    if scope.is_websocket():
        if scope.path_equals("/ws-deny"):
            return asgi_deny_ws[AsgiError, GatewayEnv, _on_mem](
                c, _id_err, UInt16(1008), "denied"
            )
        var ws_hdr = HeaderBuf()
        _ = ws_hdr.push_static["x-ws-mode", "echo"]()
        return asgi_echo_ws[AsgiError, GatewayEnv, _on_mem](
            c, _id_err, "chat.v1", ws_hdr
        )

    _ = env.state._unsafe_mut_pointer()[].requests_served.fetch_add(1)
    var route_id = StaticRouteTable[11, GATEWAY_ROUTES].dispatch(scope)

    if route_id == 1:
        return (
            HttpResponseHandle.begin(conn)
            .complete_static[200, "text/plain", AsgiError, GatewayEnv](
                c, _id_err, "ok"
            )
            .map_with_storage[Int, NoneType, _drop_http_done](c, 0)
        )

    if route_id == 2:
        var hdr = HeaderBuf()
        _ = hdr.push_static["content-type", "application/octet-stream"]()
        return asgi_echo_http[AsgiError, GatewayEnv, _on_mem](
            c, _id_err, UInt16(200), hdr
        )

    if route_id == 3:
        var hdr = HeaderBuf()
        _ = hdr.push_static["content-type", "application/octet-stream"]()
        _ = hdr.push_static["trailer", "x-asgi-trailer"]()
        var tr = HeaderBuf()
        _ = tr.push_static["x-asgi-trailer", "verified"]()
        return asgi_echo_http[AsgiError, GatewayEnv, _on_mem](
            c, _id_err, UInt16(200), hdr, True, tr
        )

    if route_id == 4:
        return _reply_with_owned_string(
            c, env, UInt16(200), False, "owned-from-AsgiPayloadSegment"
        )

    if route_id == 5:
        return asgi_tokio_blocking[AsgiError, GatewayEnv](
            c, _id_err, c_size_t(0), _cpu_compute_work
        ).flat_map_with_storage[Int, NoneType, _after_cpu_compute](c, 0)

    if route_id == 6:
        return asgi_tokio_sleep[AsgiError, GatewayEnv](
            c, _id_err, UInt64(25)
        ).flat_map_with_storage[Int, NoneType, _after_sleep](c, 0)

    if route_id == 7:
        return Effect[NoneType, AsgiError, GatewayEnv].fail[_on_mem](
            AsgiError.invalid(), c.memory()
        )

    if route_id == 8:
        return Effect[NoneType, AsgiError, GatewayEnv].leaf_reason_with_storage[
            Int, _defect_handler
        ](c, 0)

    if route_id == 9:
        var tag = String("none")
        if case .some(ext) = scope.find_extension(UInt64(777)):
            tag = ext.data_string()
        return _reply_with_owned_string(
            c, env, UInt16(200), False, String("ext=") + tag
        )

    if route_id == 10:
        try:
            var rep = env.tokio_runtime().memory_report()
            var drv_u = env.driver_mem.usage()
            var pay_u = env.payload_mem.usage()
            var cln_u = env.cleanup_mem.usage()
            var json = (
                String('{"rust_committed":')
                + String(rep.committed_bytes)
                + String(',"rust_bridge_active":')
                + String(rep.bridge.active_bytes)
                + String(',"rust_bodies_active":')
                + String(rep.bodies.active_bytes)
                + String(',"mojo_driver_active":')
                + String(drv_u.active)
                + String(',"mojo_payload_active":')
                + String(pay_u.active)
                + String(',"mojo_cleanup_active":')
                + String(cln_u.active)
                + String(',"requests_served":')
                + String(Int(env.state.value().requests_served.load()))
                + String("}")
            )
            return _reply_with_owned_string(c, env, UInt16(200), True, json)
        except err:
            return Effect[NoneType, AsgiError, GatewayEnv].fail[_on_mem](
                err, c.memory()
            )

    return (
        HttpResponseHandle.begin(conn)
        .complete_static[404, "text/plain", AsgiError, GatewayEnv](
            c, _id_err, "not found"
        )
        .map_with_storage[Int, NoneType, _drop_http_done](c, 0)
    )


def _announce_ready_and_wait(
    host: AsgiHost, c: EffectConstruction[AsgiError, GatewayEnv]
) -> Effect[NoneType, AsgiError, GatewayEnv]:
    print("READY " + host.address().address_string(), flush=True)
    return asgi_wait_for_shutdown[AsgiError, GatewayEnv](c)


def _parse_uint32(s: String, fallback: UInt32) -> UInt32:
    try:
        var v = Int(s)
        if v > 0:
            return UInt32(v)
    except:
        pass
    return fallback


def main() raises:
    # 1. Compile-time proof gates (ABI lock + 512 MB blueprint + 128 MB Rust sub-partitions + slot sizes).
    assert_c_abi_layouts()
    _ = ProtocolSpec[ASGI_PROTOCOL_HTTP1_AND_HTTP2, UInt32(5000), True, True]()
    _ = GatewayBlueprint()
    GatewayBlueprint.verify_driver_slot_layout[
        AsgiError, GatewayEnv, 4096, 64
    ]()
    GatewayBlueprint.verify_rust_subpartitions[
        RUST_HOST_META_BYTES,
        RUST_TOKIO_BYTES,
        RUST_REQUESTS_BYTES,
        RUST_BODIES_BYTES,
        RUST_WEBSOCKET_BYTES,
        RUST_BRIDGE_BYTES,
        RUST_PROCESS_BYTES,
    ]()

    # 2. Parse optional CLI flags.
    var bind_addr = String("127.0.0.1:8080")
    var max_conns = UInt32(32)
    var max_reqs = UInt32(16)
    var args = argv()
    var idx = 1
    while idx < len(args):
        var a = String(args[idx])
        if a == "--bind" and idx + 1 < len(args):
            bind_addr = String(args[idx + 1])
            idx += 2
        elif a == "--max-conns" and idx + 1 < len(args):
            max_conns = _parse_uint32(String(args[idx + 1]), max_conns)
            idx += 2
        elif a == "--max-reqs" and idx + 1 < len(args):
            max_reqs = _parse_uint32(String(args[idx + 1]), max_reqs)
            idx += 2
        else:
            idx += 1

    var tokio_cfg = AsgiTokioConfig(
        worker_threads=UInt32(2),
        max_blocking_threads=UInt32(4),
        task_admission_limit=UInt32(256),
        blocking_admission_limit=UInt32(16),
        prepared_timers=UInt32(64),
        install_os_signal_cancel=True,
    )
    var cap = AsgiHostCapacities(
        max_connections=max_conns,
        max_concurrent_requests=max_reqs,
        max_queued_requests=UInt32(16),
        queue_wait_ms=UInt32(500),
        body_frames_per_request=UInt32(8),
        max_body_chunk_bytes=UInt32(65536),
        native_byte_buffers=UInt32(32),
        native_bytes_per_buffer=UInt32(65536),
        max_response_header_fields=UInt32(32),
        max_response_header_bytes=UInt32(8192),
        max_ws_connections=UInt32(16),
        ws_max_message_bytes=UInt32(1024 * 1024),
        ws_read_buffer_bytes=UInt32(65536),
        ws_write_buffer_bytes=UInt32(65536),
        ws_max_write_buffer_bytes=UInt32(256 * 1024),
        ws_max_frame_bytes=UInt32(65536),
        max_scope_extensions=UInt32(4),
        drain_timeout_ms=UInt32(3000),
        http1_header_timeout_ms=UInt32(5000),
        idle_timeout_ms=UInt32(30000),
        protocols=ASGI_PROTOCOL_HTTP1_AND_HTTP2,
        enable_websockets=True,
        enable_lifespan=True,
    )

    # 3. Validate consumer's dedicated 128 MB Rust segment against exact untouched crate floors.
    var floor = query_rust_demand(tokio_cfg, cap)
    var align = max(64, floor.required_alignment)
    var rust_budget = AsgiRustSegmentBudget(
        total_segment_bytes=RUST_SEGMENT_BYTES - 1 * MB,
        alignment=align,
        host_meta_bytes=RUST_HOST_META_BYTES,
        tokio_bytes=RUST_TOKIO_BYTES,
        requests_bytes=RUST_REQUESTS_BYTES,
        bodies_bytes=RUST_BODIES_BYTES,
        websocket_bytes=RUST_WEBSOCKET_BYTES,
        bridge_bytes=RUST_BRIDGE_BYTES,
        optional_process_bytes=RUST_PROCESS_BYTES,
    )
    if case .some(err) = floor.validate_budget(rust_budget):
        raise Error("Rust segment budget below demand floor: " + String(err))

    # 4. Consumer carves ONE 512 MB root MemoryPlan into physically disjoint dedicated segments.
    var plan = MemoryPlan(ROOT_BUDGET_BYTES, alignment=align)
    var rust_reg = plan.partition(
        Partition[RustServerSegment](1, RUST_SEGMENT_BYTES, alignment=align)
    )
    var driver_reg = plan.partition(
        Partition[AsgiDriverSegment](8192, 4096, alignment=64)
    )
    var payload_reg = plan.partition(
        Partition[AsgiPayloadSegment](16384, 4096, alignment=64)
    )
    var cleanup_reg = plan.partition(
        Partition[AsgiCleanupSegment](4096, 4096, alignment=64)
    )
    var app_reg = plan.partition(
        Partition[AppDomainSegment](1024, 4096, alignment=64)
    )
    var sealed = plan^.seal()

    var rust_mem = rust_reg.select(RegionKey[RustServerSegment]()).try_clone()
    var driver_mem = driver_reg.select(
        RegionKey[AsgiDriverSegment]()
    ).try_clone()
    var payload_mem = payload_reg.select(
        RegionKey[AsgiPayloadSegment]()
    ).try_clone()
    var cleanup_mem = cleanup_reg.select(
        RegionKey[AsgiCleanupSegment]()
    ).try_clone()
    var app_mem = app_reg.select(RegionKey[AppDomainSegment]()).try_clone()

    var rust_alloc = RegionAllocator(rust_mem)
    var payload_alloc = RegionAllocator(payload_mem)
    var rt = AsgiTokioRuntime.prepare(
        rust_alloc, driver_mem, rust_budget, tokio_cfg
    )
    var state = (
        app_mem.reserve[GatewayState]().initialize(GatewayState()).share()
    )
    var cancel = RunCancellation.prepare(driver_mem)

    var exts = AsgiExtensions.create(driver_mem)
    exts.add_demo_header_tag(UInt64(777), "x-asgi-gateway-ext", "mojo-effect")

    var c = EffectConstruction[AsgiError, GatewayEnv](
        driver_mem.try_clone(), _on_mem
    )
    var app = (
        Effect[NoneType, AsgiError, GatewayEnv]
        .succeed[_on_mem](NoneType(), c.memory())
        .flat_map_with_storage[Int, NoneType, _gateway_dispatch](c, 0)
    )
    var policy = AsgiPolicy[AsgiError, GatewayEnv](
        HostPolicy(UInt32(3000), True, True),
        _id_err,
        _policy_on_error,
        None,
    )
    var server = AsgiServer[AsgiError, GatewayEnv](
        bind_addr, cap, policy, app^
    ).with_extensions(exts^)
    var prog = server^.with_host[NoneType, _announce_ready_and_wait, _on_mem](c)
    var env = GatewayEnv(
        driver_mem.try_clone(),
        payload_mem.try_clone(),
        cleanup_mem.try_clone(),
        rust_alloc^,
        payload_alloc^,
        rt^,
        cancel^,
        None,
        state.try_clone(),
    )

    var exit = run_effect_exit(prog^, env^)
    var started_cnt = Int(state.value().started.load())
    var stopped_cnt = Int(state.value().stopped.load())
    var served_cnt = Int(state.value().requests_served.load())
    _ = state^

    print(
        "SHUTDOWN_OK started="
        + String(started_cnt)
        + " stopped="
        + String(stopped_cnt)
        + " served="
        + String(served_cnt)
        + " rust_active="
        + String(rust_mem.usage().active)
        + " driver_active="
        + String(driver_mem.usage().active)
        + " payload_active="
        + String(payload_mem.usage().active)
        + " cleanup_active="
        + String(cleanup_mem.usage().active),
        flush=True,
    )
    _ = exit^
    _ = sealed^
