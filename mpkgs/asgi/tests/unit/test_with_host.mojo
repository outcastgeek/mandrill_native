"""Live in-process with_host test: Lifespan + HTTP/1.1 + Streaming Echo + Extension Hook + Owned Bytes + Drain."""

from std.atomic import Atomic
from std.collections import Array
from std.ffi import c_int, c_size_t, external_call
from std.testing import assert_equal, assert_true
from effect import (
    CACHE_LINE_ALIGNMENT,
    Effect,
    EffectConstruction,
    HasCancellation,
    MemoryError,
    MemoryPlan,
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
    RouteEntry,
    StaticRouteTable,
    asgi_echo_http,
    asgi_receive,
    asgi_tokio_blocking,
    query_rust_demand,
    run_effect_exit,
)


struct _RustSeg:
    pass


struct _DriverSeg:
    pass


struct _PayloadSeg:
    pass


struct _CleanupSeg:
    pass


struct _AppState(Movable, UnsafeAuditedCapture):
    var startup_count: Atomic[Int64]
    var shutdown_count: Atomic[Int64]
    var ext_seen: Atomic[Int64]

    @staticmethod
    def audit_capture():
        pass

    def __init__(out self):
        self.startup_count = Atomic[Int64](0)
        self.shutdown_count = Atomic[Int64](0)
        self.ext_seen = Atomic[Int64](0)


struct _SharedServices(Movable, UnsafeAuditedCapture):
    var driver_mem: PreparedMemory
    var cleanup_mem: PreparedMemory
    var rust_alloc: RegionAllocator
    var payload_alloc: RegionAllocator
    var rt: AsgiTokioRuntime
    var state: SharedSlot[_AppState]

    @staticmethod
    def audit_capture():
        pass

    def __init__(
        out self,
        var driver_mem: PreparedMemory,
        var cleanup_mem: PreparedMemory,
        var rust_alloc: RegionAllocator,
        var payload_alloc: RegionAllocator,
        var rt: AsgiTokioRuntime,
        var state: SharedSlot[_AppState],
    ):
        self.driver_mem = driver_mem^
        self.cleanup_mem = cleanup_mem^
        self.rust_alloc = rust_alloc^
        self.payload_alloc = payload_alloc^
        self.rt = rt^
        self.state = state^


struct _HostEnv(
    HasAsgiHostMemory,
    HasAsgiPayloadMemory,
    HasAsgiRequest,
    HasAsgiRequestBinding,
    HasCancellation,
    HasTokioRuntime,
    UnsafeAuditedCapture,
):
    comptime SharedServices = _SharedServices

    var driver_mem: PreparedMemory
    var cleanup_mem: PreparedMemory
    var rust_alloc: RegionAllocator
    var payload_alloc: RegionAllocator
    var rt: AsgiTokioRuntime
    var cancel: RunCancellation
    var conn: Optional[AsgiConnection]
    var state: SharedSlot[_AppState]

    @staticmethod
    def audit_capture():
        pass

    def __init__(
        out self,
        var driver_mem: PreparedMemory,
        var cleanup_mem: PreparedMemory,
        var rust_alloc: RegionAllocator,
        var payload_alloc: RegionAllocator,
        var rt: AsgiTokioRuntime,
        var cancel: RunCancellation,
        conn: Optional[AsgiConnection],
        var state: SharedSlot[_AppState],
    ):
        self.driver_mem = driver_mem^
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

    def snapshot_host_services(self) raises MemoryError -> _SharedServices:
        return _SharedServices(
            self.driver_mem.try_clone(),
            self.cleanup_mem.try_clone(),
            self.rust_alloc.try_clone(),
            self.payload_alloc.try_clone(),
            self.rt.try_clone(),
            self.state.try_clone(),
        )

    @staticmethod
    def bind_request(
        services: _SharedServices,
        var connection: AsgiConnection,
        var cancel: RunCancellation,
    ) raises MemoryError -> Self:
        return Self(
            services.driver_mem.try_clone(),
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


def _noop_unit(cap: Int) -> NoneType:
    return None


def _on_err(
    var err: AsgiError, c: EffectConstruction[AsgiError, _HostEnv]
) -> Effect[NoneType, AsgiError, _HostEnv]:
    return Effect[NoneType, AsgiError, _HostEnv].sync_with_storage[
        Int, _noop_unit
    ](c, 0)


def _drop_http_done(
    cap: Int, var done: HttpResponseHandle[3, False, True]
) -> NoneType:
    return None


def _drop_lifespan_done(
    cap: Int, var done: LifespanHandle[LIFESPAN_DONE]
) -> NoneType:
    return None


def _lifespan_after_shutdown_ev(
    var handle: LifespanHandle[LIFESPAN_RUNNING],
    var ev: AsgiEvent,
    mut env: _HostEnv,
) -> Effect[NoneType, AsgiError, _HostEnv]:
    var c: EffectConstruction[AsgiError, _HostEnv]
    try:
        c = EffectConstruction[AsgiError, _HostEnv](
            env.memory().try_clone(), _on_mem
        )
    except err:
        return Effect[NoneType, AsgiError, _HostEnv].refused(err^, _on_mem)
    if ev.is_lifespan_shutdown():
        _ = env.state._unsafe_mut_pointer()[].shutdown_count.fetch_add(1)
        return handle^.shutdown_complete[AsgiError, _HostEnv](
            c, _id_err
        ).map_with_storage[Int, NoneType, _drop_lifespan_done](c, 0)
    return Effect[NoneType, AsgiError, _HostEnv].succeed[_on_mem](
        NoneType(), c.memory()
    )


def _lifespan_wait_shutdown(
    cap: Int,
    var running: LifespanHandle[LIFESPAN_RUNNING],
    mut env: _HostEnv,
) -> Effect[NoneType, AsgiError, _HostEnv]:
    var c: EffectConstruction[AsgiError, _HostEnv]
    try:
        c = EffectConstruction[AsgiError, _HostEnv](
            env.memory().try_clone(), _on_mem
        )
    except err:
        return Effect[NoneType, AsgiError, _HostEnv].refused(err^, _on_mem)
    return asgi_receive[AsgiError, _HostEnv](c, _id_err).flat_map_with_storage[
        Optional[LifespanHandle[LIFESPAN_RUNNING]],
        NoneType,
        _lifespan_take_and_finish,
    ](c, Optional(running^))


def _lifespan_take_and_finish(
    cap: Optional[LifespanHandle[LIFESPAN_RUNNING]],
    var ev: AsgiEvent,
    mut env: _HostEnv,
) -> Effect[NoneType, AsgiError, _HostEnv]:
    var mut_cap = Pointer[
        Optional[LifespanHandle[LIFESPAN_RUNNING]], MutUntrackedOrigin
    ](unsafe_from_address=Int(Pointer(to=cap)))
    if mut_cap[]:
        var handle = mut_cap[].take()
        return _lifespan_after_shutdown_ev(handle^, ev^, env)
    try:
        var c = EffectConstruction[AsgiError, _HostEnv](
            env.memory().try_clone(), _on_mem
        )
        return Effect[NoneType, AsgiError, _HostEnv].succeed[_on_mem](
            NoneType(), c.memory()
        )
    except err:
        return Effect[NoneType, AsgiError, _HostEnv].refused(err^, _on_mem)


def _lifespan_after_startup_ev(
    cap: Int, var ev: AsgiEvent, mut env: _HostEnv
) -> Effect[NoneType, AsgiError, _HostEnv]:
    var c: EffectConstruction[AsgiError, _HostEnv]
    try:
        c = EffectConstruction[AsgiError, _HostEnv](
            env.memory().try_clone(), _on_mem
        )
    except err:
        return Effect[NoneType, AsgiError, _HostEnv].refused(err^, _on_mem)
    guard case .some(conn) = env.asgi_connection() else:
        return Effect[NoneType, AsgiError, _HostEnv].succeed[_on_mem](
            NoneType(), c.memory()
        )
    if ev.is_lifespan_startup():
        _ = env.state._unsafe_mut_pointer()[].startup_count.fetch_add(1)
        return (
            LifespanHandle.begin(conn)
            .startup_complete[AsgiError, _HostEnv](c, _id_err)
            .flat_map_with_storage[Int, NoneType, _lifespan_wait_shutdown](c, 0)
        )
    return Effect[NoneType, AsgiError, _HostEnv].succeed[_on_mem](
        NoneType(), c.memory()
    )


comptime _ROUTES: Array[RouteEntry, 3] = [
    RouteEntry("GET", "/health", 1),
    RouteEntry("POST", "/echo", 2),
    RouteEntry("GET", "/owned", 3),
]


def _app_dispatch(
    cap: Int, var ignored: NoneType, mut env: _HostEnv
) -> Effect[NoneType, AsgiError, _HostEnv]:
    var c: EffectConstruction[AsgiError, _HostEnv]
    try:
        c = EffectConstruction[AsgiError, _HostEnv](
            env.memory().try_clone(), _on_mem
        )
    except err:
        return Effect[NoneType, AsgiError, _HostEnv].refused(err^, _on_mem)
    guard case .some(conn) = env.asgi_connection() else:
        return Effect[NoneType, AsgiError, _HostEnv].succeed[_on_mem](
            NoneType(), c.memory()
        )
    var scope = conn.scope()
    if scope.is_lifespan():
        return asgi_receive[AsgiError, _HostEnv](
            c, _id_err
        ).flat_map_with_storage[Int, NoneType, _lifespan_after_startup_ev](c, 0)

    # Check DemoHeaderTagHook extension (id=777)
    if case .some(ext) = scope.find_extension(UInt64(777)):
        if ext.data_equals("ext-ok"):
            _ = env.state._unsafe_mut_pointer()[].ext_seen.fetch_add(1)

    var route_id = StaticRouteTable[3, _ROUTES].dispatch(scope)
    if route_id == 1:
        return (
            HttpResponseHandle.begin(conn)
            .complete_static[200, "text/plain", AsgiError, _HostEnv](
                c, _id_err, "healthy"
            )
            .map_with_storage[Int, NoneType, _drop_http_done](c, 0)
        )
    if route_id == 2:
        var hdr = HeaderBuf[1]()
        _ = hdr.push_static["content-type", "application/octet-stream"]()
        return asgi_echo_http[AsgiError, _HostEnv, _on_mem, 1, 1](
            c, _id_err, UInt16(200), hdr
        )
    if route_id == 3:
        try:
            var alloc = env.asgi_payload_allocator().allocate_bytes(11, 1)
            var msg = StaticString("mojo-zero-c").as_bytes()
            for i in range(11):
                alloc.set(i, msg[i])
            var owned = AsgiBytes.from_allocation(
                env.asgi_payload_allocator(), alloc^
            )
            return (
                HttpResponseHandle.begin(conn)
                .complete_bytes[200, "text/plain", AsgiError, _HostEnv](
                    c, _id_err, owned^
                )
                .map_with_storage[Int, NoneType, _drop_http_done](c, 0)
            )
        except err:
            return Effect[NoneType, AsgiError, _HostEnv].refused(err^, _on_mem)
    return (
        HttpResponseHandle.begin(conn)
        .complete_static[404, "text/plain", AsgiError, _HostEnv](
            c, _id_err, "not found"
        )
        .map_with_storage[Int, NoneType, _drop_http_done](c, 0)
    )


def _raw_http_exchange(port: UInt16, raw_req: String) -> String:
    var fd = external_call["socket", c_int](c_int(2), c_int(1), c_int(0))
    if fd < 0:
        return String("")
    var sa = Array[UInt8, 16](fill=UInt8(0))
    from std.sys.info import CompilationTarget

    comptime if CompilationTarget.is_macos():
        sa[0] = UInt8(16)
        sa[1] = UInt8(2)
    else:
        sa[0] = UInt8(2)
        sa[1] = UInt8(0)
    sa[2] = UInt8((Int(port) >> 8) & 0xFF)
    sa[3] = UInt8(Int(port) & 0xFF)
    sa[4] = UInt8(127)
    sa[5] = UInt8(0)
    sa[6] = UInt8(0)
    sa[7] = UInt8(1)
    if external_call["connect", c_int](fd, Pointer(to=sa[0]), c_int(16)) != 0:
        _ = external_call["close", c_int](fd)
        return String("")
    var req_bytes = raw_req.as_bytes()
    _ = external_call["send", c_size_t](
        fd, req_bytes.unsafe_ptr(), c_size_t(len(req_bytes)), c_int(0)
    )
    var out = String()
    var buf = Array[UInt8, 512](fill=UInt8(0))
    while True:
        var n = external_call["recv", Int](
            fd, Pointer(to=buf[0]), c_size_t(512), c_int(0)
        )
        if n <= 0:
            break
        for i in range(n):
            out += chr(Int(buf[i]))
    _ = external_call["close", c_int](fd)
    return out^


def _client_probe_job(ctx: c_size_t) abi("C") -> Int32:
    var port = UInt16(Int(ctx))
    # 1. GET /health
    var r1 = _raw_http_exchange(
        port,
        "GET /health HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n",
    )
    if (
        "200 OK" not in r1
        or "healthy" not in r1
        or "x-demo-ext: ext-ok" not in r1
    ):
        return Int32(1)
    # 2. POST /echo streaming zero-copy
    var r2 = _raw_http_exchange(
        port,
        (
            "POST /echo HTTP/1.1\r\nHost: localhost\r\nContent-Length:"
            " 14\r\nConnection: close\r\n\r\nstream-payload"
        ),
    )
    if "200 OK" not in r2 or "stream-payload" not in r2:
        return Int32(2)
    # 3. GET /owned zero-copy Mojo AsgiPayloadSegment -> Hyper Bytes::from_owner
    var r3 = _raw_http_exchange(
        port,
        "GET /owned HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n",
    )
    if "200 OK" not in r3 or "mojo-zero-c" not in r3:
        return Int32(3)
    # 4. GET /missing -> 404
    var r4 = _raw_http_exchange(
        port,
        "GET /missing HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n",
    )
    if "404 Not Found" not in r4:
        return Int32(4)
    return Int32(0)


def _use_live_host(
    host: AsgiHost, c: EffectConstruction[AsgiError, _HostEnv]
) -> Effect[Int32, AsgiError, _HostEnv]:
    return asgi_tokio_blocking[AsgiError, _HostEnv](
        c, _id_err, c_size_t(Int(host.port())), _client_probe_job
    )


def main() raises:
    var tokio_cfg = AsgiTokioConfig(
        worker_threads=UInt32(2),
        max_blocking_threads=UInt32(2),
        task_admission_limit=UInt32(16),
        blocking_admission_limit=UInt32(4),
        prepared_timers=UInt32(16),
        install_os_signal_cancel=False,
        diag_entries=UInt32(64),
        diag_messages=UInt32(64),
        diag_bytes_per_message=UInt32(256),
        diag_snapshots=UInt32(2),
    )
    var cap = AsgiHostCapacities(
        max_connections=UInt32(16),
        max_concurrent_requests=UInt32(8),
        max_queued_requests=UInt32(4),
        queue_wait_ms=UInt32(1000),
        body_frames_per_request=UInt32(8),
        max_body_chunk_bytes=UInt32(16384),
        native_byte_buffers=UInt32(16),
        native_bytes_per_buffer=UInt32(16384),
        max_response_header_fields=UInt32(32),
        max_response_header_bytes=UInt32(4096),
        max_ws_connections=UInt32(4),
        ws_max_message_bytes=UInt32(65536),
        ws_read_buffer_bytes=UInt32(16384),
        ws_write_buffer_bytes=UInt32(16384),
        ws_max_write_buffer_bytes=UInt32(65536),
        ws_max_frame_bytes=UInt32(16384),
        max_scope_extensions=UInt32(4),
        drain_timeout_ms=UInt32(2000),
        http1_header_timeout_ms=UInt32(5000),
        idle_timeout_ms=UInt32(10000),
        protocols=ASGI_PROTOCOL_HTTP1_AND_HTTP2,
        enable_websockets=True,
        enable_lifespan=True,
    )
    var floor = query_rust_demand(tokio_cfg, cap)
    var align = max(CACHE_LINE_ALIGNMENT, floor.required_alignment)
    var host_meta = floor.min_host_meta_bytes + 512 * 1024
    var tokio_b = floor.min_tokio_bytes + 128 * 1024
    var reqs_b = floor.min_requests_bytes + 256 * 1024
    var bodies_b = floor.min_bodies_bytes + 256 * 1024
    var ws_b = floor.min_websocket_bytes + 64 * 1024
    var bridge_b = floor.min_bridge_bytes + 64 * 1024
    var rust_total = (
        host_meta + tokio_b + reqs_b + bodies_b + ws_b + bridge_b + 1024 * 1024
    )
    var budget = AsgiRustSegmentBudget(
        total_segment_bytes=rust_total,
        alignment=align,
        host_meta_bytes=host_meta,
        tokio_bytes=tokio_b,
        requests_bytes=reqs_b,
        bodies_bytes=bodies_b,
        websocket_bytes=ws_b,
        bridge_bytes=bridge_b,
        optional_process_bytes=0,
    )
    var rust_seg_cap = rust_total + 1024 * 1024
    var plan = MemoryPlan(rust_seg_cap + 24 * 1024 * 1024, alignment=align)
    var rust_reg = plan.partition(
        Partition[_RustSeg](1, rust_seg_cap, alignment=align)
    )
    var driver_reg = plan.partition(
        Partition[_DriverSeg](1024, 4096, alignment=CACHE_LINE_ALIGNMENT)
    )
    var payload_reg = plan.partition(
        Partition[_PayloadSeg](128, 4096, alignment=CACHE_LINE_ALIGNMENT)
    )
    var cleanup_reg = plan.partition(
        Partition[_CleanupSeg](256, 4096, alignment=CACHE_LINE_ALIGNMENT)
    )
    var sealed = plan^.seal()

    var rust_mem = rust_reg.select(RegionKey[_RustSeg]()).try_clone()
    var driver_mem = driver_reg.select(RegionKey[_DriverSeg]()).try_clone()
    var payload_mem = payload_reg.select(RegionKey[_PayloadSeg]()).try_clone()
    var cleanup_mem = cleanup_reg.select(RegionKey[_CleanupSeg]()).try_clone()

    var rust_alloc = RegionAllocator(rust_mem)
    var payload_alloc = RegionAllocator(payload_mem)
    var rt = AsgiTokioRuntime.prepare(rust_alloc, driver_mem, budget, tokio_cfg)
    var state = driver_mem.reserve[_AppState]().initialize(_AppState()).share()
    var cancel = RunCancellation.prepare(driver_mem)

    var exts = AsgiExtensions.create(driver_mem)
    exts.add_demo_header_tag(UInt64(777), "x-demo-ext", "ext-ok")

    var c = EffectConstruction[AsgiError, _HostEnv](
        driver_mem.try_clone(), _on_mem
    )
    var app = (
        Effect[NoneType, AsgiError, _HostEnv]
        .succeed[_on_mem](NoneType(), c.memory())
        .flat_map_with_storage[Int, NoneType, _app_dispatch](c, 0)
    )
    var policy = AsgiPolicy[AsgiError, _HostEnv](
        HostPolicy(UInt32(2000), True, True), _id_err, _on_err, None
    )
    var server = AsgiServer[AsgiError, _HostEnv](
        "127.0.0.1:0", cap, policy, app^
    ).with_extensions(exts^)
    var prog = server^.with_host[Int32, _use_live_host, _on_mem](c)
    var env = _HostEnv(
        driver_mem.try_clone(),
        cleanup_mem.try_clone(),
        rust_alloc^,
        payload_alloc^,
        rt^,
        cancel^,
        None,
        state.try_clone(),
    )
    var exit = run_effect_exit(prog^, env^)
    assert_true(exit.is_success())
    var probe_rc: Int32
    try:
        probe_rc = exit^.take()
    except reason:
        _ = reason^
        raise Error("expected success exit in test_with_host")
    assert_equal(probe_rc, Int32(0))

    # Verify Lifespan startup + shutdown and Extension Hook projection ran cleanly!
    assert_equal(Int(state.value().startup_count.load()), 1)
    assert_equal(Int(state.value().shutdown_count.load()), 1)
    assert_true(Int(state.value().ext_seen.load()) >= 4)

    _ = state^
    assert_equal(rust_mem.usage().active, 0)
    assert_equal(driver_mem.usage().active, 0)
    assert_equal(payload_mem.usage().active, 0)
    assert_equal(cleanup_mem.usage().active, 0)
    _ = sealed^
    print("PASS: test_with_host")
