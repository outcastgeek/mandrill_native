"""Live in-process tests for AsgiPolicy raw Exit[NoneType, E] semantics (Expected/Defect/Finalization/Committed)."""

from std.atomic import Atomic
from std.collections import Array
from std.ffi import c_int, c_size_t, external_call
from std.testing import assert_equal, assert_true
from effect import (
    CACHE_LINE_ALIGNMENT,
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
    AsgiHost,
    AsgiHostCapacities,
    AsgiPolicy,
    AsgiRustSegmentBudget,
    AsgiScope,
    AsgiServer,
    AsgiTokioConfig,
    AsgiTokioRuntime,
    HasAsgiHostMemory,
    HasAsgiRequest,
    HasAsgiRequestBinding,
    HasTokioRuntime,
    HeaderBuf,
    HostPolicy,
    HttpPhase,
    HttpResponseHandle,
    asgi_send_http_complete,
    asgi_send_http_start,
    asgi_tokio_blocking,
    query_rust_demand,
    run_effect_exit,
)


struct _RustSeg:
    pass


struct _DriverSeg:
    pass


struct _CleanupSeg:
    pass


struct _PolicyCounters(Movable, UnsafeAuditedCapture):
    var on_error_calls: Atomic[Int64]
    var on_exit_success: Atomic[Int64]
    var on_exit_expected: Atomic[Int64]
    var on_exit_defect: Atomic[Int64]

    @staticmethod
    def audit_capture():
        pass

    def __init__(out self):
        self.on_error_calls = Atomic[Int64](0)
        self.on_exit_success = Atomic[Int64](0)
        self.on_exit_expected = Atomic[Int64](0)
        self.on_exit_defect = Atomic[Int64](0)


struct _SharedServices(Movable, UnsafeAuditedCapture):
    var driver_mem: PreparedMemory
    var cleanup_mem: PreparedMemory
    var rust_alloc: RegionAllocator
    var rt: AsgiTokioRuntime
    var counters: SharedSlot[_PolicyCounters]

    @staticmethod
    def audit_capture():
        pass

    def __init__(
        out self,
        var driver_mem: PreparedMemory,
        var cleanup_mem: PreparedMemory,
        var rust_alloc: RegionAllocator,
        var rt: AsgiTokioRuntime,
        var counters: SharedSlot[_PolicyCounters],
    ):
        self.driver_mem = driver_mem^
        self.cleanup_mem = cleanup_mem^
        self.rust_alloc = rust_alloc^
        self.rt = rt^
        self.counters = counters^


struct _PolicyEnv(
    HasAsgiHostMemory,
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
    var rt: AsgiTokioRuntime
    var cancel: RunCancellation
    var conn: Optional[AsgiConnection]
    var counters: SharedSlot[_PolicyCounters]

    @staticmethod
    def audit_capture():
        pass

    def __init__(
        out self,
        var driver_mem: PreparedMemory,
        var cleanup_mem: PreparedMemory,
        var rust_alloc: RegionAllocator,
        var rt: AsgiTokioRuntime,
        var cancel: RunCancellation,
        conn: Optional[AsgiConnection],
        var counters: SharedSlot[_PolicyCounters],
    ):
        self.driver_mem = driver_mem^
        self.cleanup_mem = cleanup_mem^
        self.rust_alloc = rust_alloc^
        self.rt = rt^
        self.cancel = cancel^
        self.conn = conn
        self.counters = counters^

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.driver_mem

    def asgi_driver_memory(ref self) -> ref[self] PreparedMemory:
        return self.driver_mem

    def asgi_cleanup_memory(ref self) -> ref[self] PreparedMemory:
        return self.cleanup_mem

    def rust_server_allocator(ref self) -> ref[self] RegionAllocator:
        return self.rust_alloc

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
            self.rt.try_clone(),
            self.counters.try_clone(),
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
            services.rt.try_clone(),
            cancel^,
            connection,
            services.counters.try_clone(),
        )


def _on_mem(err: MemoryError) -> AsgiError:
    return AsgiError.from_memory(err)


def _id_err(err: AsgiError) -> AsgiError:
    return err


def _bump_on_error(cap: Int, mut env: _PolicyEnv) -> Exit[NoneType, AsgiError]:
    _ = env.counters._unsafe_mut_pointer()[].on_error_calls.fetch_add(1)
    return Exit[NoneType, AsgiError].success(None)


def _on_error_handler(
    var err: AsgiError, c: EffectConstruction[AsgiError, _PolicyEnv]
) -> Effect[NoneType, AsgiError, _PolicyEnv]:
    # Record `on_error` call and send HTTP 418 (if error is Protocol, fail again to test non-recursion!).
    var bump = Effect[NoneType, AsgiError, _PolicyEnv].leaf_reason_with_storage[
        Int, _bump_on_error
    ](c, 0)
    if err.is_protocol():
        return bump^.flat_map_with_storage[Int, NoneType, _fail_recursively](
            c, 0
        )
    return bump^.flat_map_with_storage[Int, NoneType, _send_418](c, 0)


def _fail_recursively(
    cap: Int, var ignored: NoneType, mut env: _PolicyEnv
) -> Effect[NoneType, AsgiError, _PolicyEnv]:
    try:
        var c = EffectConstruction[AsgiError, _PolicyEnv](
            env.memory().try_clone(), _on_mem
        )
        return Effect[NoneType, AsgiError, _PolicyEnv].fail[_on_mem](
            AsgiError.invalid(), c.memory()
        )
    except err:
        return Effect[NoneType, AsgiError, _PolicyEnv].refused(err^, _on_mem)


def _send_418(
    cap: Int, var ignored: NoneType, mut env: _PolicyEnv
) -> Effect[NoneType, AsgiError, _PolicyEnv]:
    try:
        var c = EffectConstruction[AsgiError, _PolicyEnv](
            env.memory().try_clone(), _on_mem
        )
        var hdr = HeaderBuf[1]()
        _ = hdr.push_static["content-type", "text/plain"]()
        return asgi_send_http_complete[AsgiError, _PolicyEnv, 1](
            c, _id_err, UInt16(418), hdr, AsgiBytes.from_static("teapot")
        )
    except err:
        return Effect[NoneType, AsgiError, _PolicyEnv].refused(err^, _on_mem)


def _defect_leaf(cap: Int, mut env: _PolicyEnv) -> Exit[NoneType, AsgiError]:
    return Exit[NoneType, AsgiError].failure(
        FailureReason[AsgiError].defected(
            Defect.static_message("intentional defect")
        )
    )


def _dispatch_policy_app(
    cap: Int, var ignored: NoneType, mut env: _PolicyEnv
) -> Effect[NoneType, AsgiError, _PolicyEnv]:
    var c: EffectConstruction[AsgiError, _PolicyEnv]
    try:
        c = EffectConstruction[AsgiError, _PolicyEnv](
            env.memory().try_clone(), _on_mem
        )
    except err:
        return Effect[NoneType, AsgiError, _PolicyEnv].refused(err^, _on_mem)
    guard case .some(conn) = env.asgi_connection() else:
        return Effect[NoneType, AsgiError, _PolicyEnv].succeed[_on_mem](
            NoneType(), c.memory()
        )
    var scope = conn.scope()
    if scope.path_equals("/expected"):
        return Effect[NoneType, AsgiError, _PolicyEnv].fail[_on_mem](
            AsgiError.invalid(), c.memory()
        )
    if scope.path_equals("/expected-recursive"):
        return Effect[NoneType, AsgiError, _PolicyEnv].fail[_on_mem](
            AsgiError.protocol(), c.memory()
        )
    if scope.path_equals("/defect"):
        return Effect[NoneType, AsgiError, _PolicyEnv].leaf_reason_with_storage[
            Int, _defect_leaf
        ](c, 0)
    if scope.path_equals("/committed-err"):
        var hdr = HeaderBuf[1]()
        _ = hdr.push_static["content-type", "text/plain"]()
        return asgi_send_http_start[AsgiError, _PolicyEnv, 1](
            c, _id_err, UInt16(200), hdr, False
        ).flat_map_with_storage[Int, NoneType, _fail_recursively](c, 0)
    return (
        HttpResponseHandle.begin(conn)
        .complete_static[200, "text/plain", AsgiError, _PolicyEnv](
            c, _id_err, "ok"
        )
        .map_with_storage[Int, NoneType, _drop_http_done](c, 0)
    )


def _drop_http_done(
    cap: Int, var done: HttpResponseHandle[HttpPhase.complete, False, True]
) -> NoneType:
    return None


# Minimal POSIX loopback HTTP/1.1 client for in-process `with_host` tests (macOS/Linux).
def _http_get_status(port: UInt16, path: StaticString) -> Int32:
    # AF_INET=2, SOCK_STREAM=1
    var fd = external_call["socket", c_int](c_int(2), c_int(1), c_int(0))
    if fd < 0:
        return Int32(-1)
    var sa = Array[UInt8, 16](fill=UInt8(0))
    # macOS sockaddr_in: sin_len=16, sin_family=2; Linux sin_family=2 LE.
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
    var rc = external_call["connect", c_int](fd, Pointer(to=sa[0]), c_int(16))
    if rc != 0:
        _ = external_call["close", c_int](fd)
        return Int32(-2)
    var req = (
        String("GET ")
        + String(path)
        + String(" HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
    )
    var req_bytes = req.as_bytes()
    _ = external_call["send", c_size_t](
        fd, req_bytes.unsafe_ptr(), c_size_t(len(req_bytes)), c_int(0)
    )
    var resp = Array[UInt8, 512](fill=UInt8(0))
    var n = external_call["recv", Int](
        fd, Pointer(to=resp[0]), c_size_t(512), c_int(0)
    )
    _ = external_call["close", c_int](fd)
    if n < 12:
        return Int32(-3)
    # Parse "HTTP/1.1 XYZ"
    var d0 = Int32(resp[9]) - Int32(ord("0"))
    var d1 = Int32(resp[10]) - Int32(ord("0"))
    var d2 = Int32(resp[11]) - Int32(ord("0"))
    return d0 * 100 + d1 * 10 + d2


@fieldwise_init
struct _ProbeArgs(Copyable, ImplicitlyCopyable, Movable):
    var port: UInt16
    var s_ok: Int32
    var s_expected: Int32
    var s_defect: Int32
    var s_recursive: Int32
    var s_committed: Int32


def _run_policy_probes(ctx: c_size_t) abi(.c) -> Int32:
    var args = Pointer[_ProbeArgs, MutUnsafeUntrackedOrigin](
        unsafe_from_address=Int(ctx)
    )
    args[].s_ok = _http_get_status(args[].port, "/ok")
    args[].s_expected = _http_get_status(args[].port, "/expected")
    args[].s_defect = _http_get_status(args[].port, "/defect")
    args[].s_recursive = _http_get_status(args[].port, "/expected-recursive")
    args[].s_committed = _http_get_status(args[].port, "/committed-err")
    return Int32(0)


def _use_policy_host(
    host: AsgiHost, c: EffectConstruction[AsgiError, _PolicyEnv]
) -> Effect[Int32, AsgiError, _PolicyEnv]:
    return (
        Effect[Int32, AsgiError, _PolicyEnv]
        .leaf_reason_with_storage[UInt16, _launch_probe](c, host.port())
        .flat_map_with_storage[Int, Int32, _run_probe_blocking](
            c, Int(host.port())
        )
    )


def _launch_probe(port: UInt16, mut env: _PolicyEnv) -> Exit[Int32, AsgiError]:
    return Exit[Int32, AsgiError].success(Int32(port))


def _run_probe_blocking(
    port_int: Int, var ignored: Int32, mut env: _PolicyEnv
) -> Effect[Int32, AsgiError, _PolicyEnv]:
    try:
        var c = EffectConstruction[AsgiError, _PolicyEnv](
            env.memory().try_clone(), _on_mem
        )
        var args_slot = (
            env.memory()
            .reserve[_ProbeArgs]()
            .initialize(_ProbeArgs(UInt16(port_int), 0, 0, 0, 0, 0))
        )
        var raw_addr = c_size_t(args_slot.address())
        # Pin args inside a SharedSlot so it lives through the blocking call and verify after!
        var shared_args = args_slot^.share()
        return asgi_tokio_blocking[AsgiError, _PolicyEnv](
            c, _id_err, raw_addr, _run_policy_probes
        ).map_with_storage[
            SharedSlot[_ProbeArgs], Int32, _verify_probe_results
        ](
            c, shared_args^
        )
    except err:
        return Effect[Int32, AsgiError, _PolicyEnv].refused(err^, _on_mem)


def _verify_probe_results(args: SharedSlot[_ProbeArgs], var rc: Int32) -> Int32:
    ref a = args.value()
    if a.s_ok != 200:
        return Int32(1000) + a.s_ok
    if a.s_expected != 418:
        return Int32(2000) + a.s_expected
    if a.s_defect != 500:
        return Int32(3000) + a.s_defect
    # Recursive on_error failure must NOT re-enter on_error (returns 500 or closed).
    if a.s_recursive == 418:
        return Int32(4000)
    # Committed header already sent 200 -> on_error must NOT be called.
    if a.s_committed != 200:
        return Int32(5000) + a.s_committed
    return Int32(0)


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
        max_ws_connections=UInt32(2),
        ws_max_message_bytes=UInt32(16384),
        ws_read_buffer_bytes=UInt32(8192),
        ws_write_buffer_bytes=UInt32(8192),
        ws_max_write_buffer_bytes=UInt32(16384),
        ws_max_frame_bytes=UInt32(8192),
        max_scope_extensions=UInt32(4),
        drain_timeout_ms=UInt32(2000),
        http1_header_timeout_ms=UInt32(5000),
        idle_timeout_ms=UInt32(10000),
        protocols=ASGI_PROTOCOL_HTTP1_AND_HTTP2,
        enable_websockets=False,
        enable_lifespan=False,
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
    var plan = MemoryPlan(rust_seg_cap + 16 * 1024 * 1024, alignment=align)
    var rust_reg = plan.partition(
        Partition[_RustSeg](1, rust_seg_cap, alignment=align)
    )
    var driver_reg = plan.partition(
        Partition[_DriverSeg](1024, 4096, alignment=CACHE_LINE_ALIGNMENT)
    )
    var cleanup_reg = plan.partition(
        Partition[_CleanupSeg](256, 4096, alignment=CACHE_LINE_ALIGNMENT)
    )
    var sealed = plan^.seal()

    var rust_mem = rust_reg.select(RegionKey[_RustSeg]()).try_clone()
    var driver_mem = driver_reg.select(RegionKey[_DriverSeg]()).try_clone()
    var cleanup_mem = cleanup_reg.select(RegionKey[_CleanupSeg]()).try_clone()
    var rust_alloc = RegionAllocator(rust_mem)

    var rt = AsgiTokioRuntime.prepare(rust_alloc, driver_mem, budget, tokio_cfg)
    var counters = (
        driver_mem.reserve[_PolicyCounters]()
        .initialize(_PolicyCounters())
        .share()
    )
    var cancel = RunCancellation.prepare(driver_mem)

    var c = EffectConstruction[AsgiError, _PolicyEnv](
        driver_mem.try_clone(), _on_mem
    )
    var app = (
        Effect[NoneType, AsgiError, _PolicyEnv]
        .succeed[_on_mem](NoneType(), c.memory())
        .flat_map_with_storage[Int, NoneType, _dispatch_policy_app](c, 0)
    )

    var policy = AsgiPolicy[AsgiError, _PolicyEnv](
        HostPolicy(UInt32(2000), True, True),
        _id_err,
        _on_error_handler,
        None,
    )
    var server = AsgiServer[AsgiError, _PolicyEnv](
        "127.0.0.1:0", cap, policy, app^
    )
    var prog = server^.with_host[Int32, _use_policy_host, _on_mem](c)
    var env = _PolicyEnv(
        driver_mem.try_clone(),
        cleanup_mem.try_clone(),
        rust_alloc^,
        rt^,
        cancel^,
        None,
        counters.try_clone(),
    )
    var exit = run_effect_exit(prog^, env^)
    assert_true(exit.is_success())
    var probe_rc: Int32
    try:
        probe_rc = exit^.take()
    except reason:
        _ = reason^
        raise Error("expected success exit in test_policy_exits")
    assert_equal(probe_rc, Int32(0))

    # Exactly 2 `on_error` invocations: /expected and /expected-recursive (ONCE each).
    # /defect and /committed-err MUST NOT have called `on_error`!
    assert_equal(Int(counters.value().on_error_calls.load()), 2)

    _ = counters^
    assert_equal(rust_mem.usage().active, 0)
    assert_equal(driver_mem.usage().active, 0)
    assert_equal(cleanup_mem.usage().active, 0)
    _ = sealed^
    print("PASS: test_policy_exits")
