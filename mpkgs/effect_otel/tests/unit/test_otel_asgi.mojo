"""Live Mojo ASGI + OpenTelemetry `RequestHooks` integration test.

Linked against ONE deduplicated Rust staticlib bundle (`rust.addBundle`) combining
`asgi-server-core` (`otel`) + `effect-otel-mojo-bridge` (`server`) + `effect-tracing-mojo-bridge`.

Verifies:
1. Dedicated `Region[OtelSeg]` + `Region[AsgiRustSeg]` inside ONE root `MemoryPlan`
2. `install_otel_hook(exts, providers)` installs untouched `effect_otel::server::RequestHooks`
3. Live HTTP/1.1 requests with W3C `traceparent` + `baggage` headers across BOTH:
   - Tier-1 `fast_sync` (`GET /fast`)
   - Tier-2 async `Effect` (`GET /async`)
4. `OtelRequestContext.from_scope(scope)` reads `EXT_OTEL_CONTEXT` with matching `trace_id`,
   `parent_span_id`, new Server `span_id != parent_span_id`, and `baggage["cafe"] == "espresso"`
5. `AsgiServer` drains cleanly BEFORE `providers.close(True)` runs ordered `Logs -> Traces -> Metrics`
6. Zero active slots across EVERY segment (`otel_mem`, `rust_mem`, `driver_mem`, `payload_mem`, `cleanup_mem`)!
"""

from std.atomic import Atomic
from std.collections import Array
from std.ffi import c_int, c_size_t, external_call
from std.testing import assert_equal, assert_true
from effect import (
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
    ASGI_DONE_QUICK_REPLY,
    ASGI_PENDING,
    ASGI_PROTOCOL_HTTP1_AND_HTTP2,
    AsgiConnection,
    AsgiError,
    AsgiExtensions,
    AsgiHost,
    AsgiHostCapacities,
    AsgiPolicy,
    AsgiRustSegmentBudget,
    AsgiScope,
    AsgiServer,
    AsgiTokioConfig,
    AsgiTokioRuntime,
    CAsgiQuickReply,
    CAsgiSlice,
    HasAsgiHostMemory,
    HasAsgiPayloadMemory,
    HasAsgiRequest,
    HasAsgiRequestBinding,
    HasTokioRuntime,
    HostPolicy,
    HttpPhase,
    HttpResponseHandle,
    RouteEntry,
    StaticRouteTable,
    asgi_tokio_blocking,
    query_rust_demand,
    run_effect_exit,
)
from asgi.ffi import ASGI_QUICK_BODY_STATIC
from effect_otel import (
    OTEL_LOG_ROUTING_EFFECT_ONLY,
    OTEL_PROVIDER_IN_MEMORY,
    OTEL_SIGNAL_LOGS,
    OTEL_SIGNAL_METRICS,
    OTEL_SIGNAL_NONE,
    OTEL_SIGNAL_TRACES,
    OTEL_SPAN_LEVEL_INFO,
    OTEL_TEMPORALITY_CUMULATIVE,
    OtelCapacity,
    OtelExportLimits,
    OtelProviders,
    OtelRequestContext,
    OtelSegmentBudget,
    StaticBatchLimits,
    StaticOtelCapacity,
    TraceId,
    install_otel_hook,
    query_otel_demand,
)

comptime EXPECTED_TRACE_HEX = StaticString("aabbccddeeff00112233445566778899")
comptime EXPECTED_PARENT_HEX = StaticString("1020304050607080")


struct _OtelSeg:
    pass


struct _RustSeg:
    pass


struct _DriverSeg:
    pass


struct _PayloadSeg:
    pass


struct _CleanupSeg:
    pass


struct _OtelAsgiObservations(Movable, UnsafeAuditedCapture):
    var fast_hits: Atomic[Int64]
    var async_hits: Atomic[Int64]
    var trace_matched: Atomic[Int64]
    var parent_matched: Atomic[Int64]
    var baggage_matched: Atomic[Int64]

    @staticmethod
    def audit_capture():
        pass

    def __init__(out self):
        self.fast_hits = Atomic[Int64](0)
        self.async_hits = Atomic[Int64](0)
        self.trace_matched = Atomic[Int64](0)
        self.parent_matched = Atomic[Int64](0)
        self.baggage_matched = Atomic[Int64](0)


struct _SharedServices(Movable, UnsafeAuditedCapture):
    var driver_mem: PreparedMemory
    var cleanup_mem: PreparedMemory
    var rust_alloc: RegionAllocator
    var payload_alloc: RegionAllocator
    var rt: AsgiTokioRuntime
    var obs: SharedSlot[_OtelAsgiObservations]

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
        var obs: SharedSlot[_OtelAsgiObservations],
    ):
        self.driver_mem = driver_mem^
        self.cleanup_mem = cleanup_mem^
        self.rust_alloc = rust_alloc^
        self.payload_alloc = payload_alloc^
        self.rt = rt^
        self.obs = obs^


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
    var obs: SharedSlot[_OtelAsgiObservations]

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
        var obs: SharedSlot[_OtelAsgiObservations],
    ):
        self.driver_mem = driver_mem^
        self.cleanup_mem = cleanup_mem^
        self.rust_alloc = rust_alloc^
        self.payload_alloc = payload_alloc^
        self.rt = rt^
        self.cancel = cancel^
        self.conn = conn
        self.obs = obs^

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
            self.obs.try_clone(),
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
            services.obs.try_clone(),
        )


def _record_otel_scope(
    scope: AsgiScope,
    obs: SharedSlot[_OtelAsgiObservations],
    ctrl_mem: PreparedMemory,
):
    var maybe = OtelRequestContext.from_scope(scope)
    if not maybe:
        return
    var req_ctx = maybe.take()
    var ptr = obs._unsafe_mut_pointer()
    if req_ctx.is_valid and req_ctx.trace_id.to_hex() == String(
        EXPECTED_TRACE_HEX
    ):
        _ = ptr[].trace_matched.fetch_add(1)
    if (
        req_ctx.has_parent
        and req_ctx.parent_span_id.to_hex() == String(EXPECTED_PARENT_HEX)
        and req_ctx.span_id.to_hex() != String(EXPECTED_PARENT_HEX)
    ):
        _ = ptr[].parent_matched.fetch_add(1)
    try:
        if case .some(bag_val) = req_ctx.baggage_get("cafe", ctrl_mem):
            if bag_val == "espresso":
                _ = ptr[].baggage_matched.fetch_add(1)
    except:
        pass


def _fast_sync_handler(
    scope: AsgiScope,
    services: _SharedServices,
    mut out_reply: CAsgiQuickReply,
) -> Int32:
    if scope.method_equals("GET") and scope.path_equals("/fast"):
        _ = services.obs._unsafe_mut_pointer()[].fast_hits.fetch_add(1)
        _record_otel_scope(scope, services.obs, services.driver_mem)
        var body = StaticString("mojo-fast-otel")
        var raw = body.as_bytes()
        out_reply.status = UInt16(200)
        out_reply.body_kind = ASGI_QUICK_BODY_STATIC
        out_reply.static_body = CAsgiSlice(
            c_size_t(Int(raw.unsafe_ptr())), c_size_t(len(raw))
        )
        return ASGI_DONE_QUICK_REPLY
    return ASGI_PENDING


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
    cap: Int, var done: HttpResponseHandle[HttpPhase.complete, False, True]
) -> NoneType:
    return None


comptime _ROUTES: Array[RouteEntry, 1] = [RouteEntry("GET", "/async", 1)]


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
    var route_id = StaticRouteTable[1, _ROUTES].dispatch(scope)
    if route_id == 1:
        _ = env.obs._unsafe_mut_pointer()[].async_hits.fetch_add(1)
        _record_otel_scope(scope, env.obs, env.driver_mem)
        return (
            HttpResponseHandle.begin(conn)
            .complete_static[200, "text/plain", AsgiError, _HostEnv](
                c, _id_err, "mojo-async-otel"
            )
            .map_with_storage[Int, NoneType, _drop_http_done](c, 0)
        )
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


def _client_probe_job(ctx: c_size_t) abi(.c) -> Int32:
    var port = UInt16(Int(ctx))
    var r1 = _raw_http_exchange(
        port,
        (
            "GET /fast HTTP/1.1\r\nHost: localhost\r\ntraceparent:"
            " 00-aabbccddeeff00112233445566778899-1020304050607080-01\r\nbaggage:"
            " cafe=espresso\r\nConnection: close\r\n\r\n"
        ),
    )
    if "200 OK" not in r1 or "mojo-fast-otel" not in r1:
        return Int32(1)
    var r2 = _raw_http_exchange(
        port,
        (
            "GET /async HTTP/1.1\r\nHost: localhost\r\ntraceparent:"
            " 00-aabbccddeeff00112233445566778899-1020304050607080-01\r\nbaggage:"
            " cafe=espresso\r\nConnection: close\r\n\r\n"
        ),
    )
    if "200 OK" not in r2 or "mojo-async-otel" not in r2:
        return Int32(2)
    return Int32(0)


def _use_live_host(
    host: AsgiHost, c: EffectConstruction[AsgiError, _HostEnv]
) -> Effect[Int32, AsgiError, _HostEnv]:
    return asgi_tokio_blocking[AsgiError, _HostEnv](
        c, _id_err, c_size_t(Int(host.port())), _client_probe_job
    )


def main() raises:
    # 1. Query exact memory floors for BOTH OTel AND ASGI!
    var otel_cap = StaticOtelCapacity[
        spans=32,
        name_bytes=128,
        annotations=8,
        annotation_bytes=512,
        signal_records=16,
        signal_record_bytes=2048,
        event_name_bytes=128,
        signal_attributes=16,
        signal_links=4,
        metric_descriptors=16,
        metric_series_per_descriptor=8,
        metric_drafts=4,
        metric_labels_per_series=8,
        metric_label_bytes_per_series=512,
        propagation_carriers=8,
        propagation_fields=16,
        propagation_values=32,
        propagation_bytes=2048,
        export_batches=4,
        export_bytes_per_batch=4096,
        controls_frames=64,
        diagnostic_entries=16,
        diagnostic_message_bytes=256,
        diagnostic_snapshots=2,
        lifecycle_additional_observers=2,
        shutdown_workers=1,
        shutdown_panic_bytes=256,
        shutdown_worker_stack_bytes=1024 * 1024,
        parker_slots=4,
        run_frame_size=4096,
        blocking_queue_capacity=4,
        blocking_workers=1,
        context_slots=16,
    ]().to_capacity()
    var otel_floor = query_otel_demand(otel_cap)
    var otel_align = max(64, otel_floor.required_alignment)
    var o_sig = otel_floor.min_signals_bytes + 64 * 1024
    var o_met = otel_floor.min_metrics_bytes + 64 * 1024
    var o_car = otel_floor.min_carriers_bytes + 32 * 1024
    var o_exp = otel_floor.min_export_bytes + 32 * 1024
    var o_lc = otel_floor.min_lifecycle_bytes + 128 * 1024
    var o_sd = otel_floor.min_shutdown_bytes + 64 * 1024
    var otel_total = o_sig + o_met + o_car + o_exp + o_lc + o_sd + 128 * 1024
    var otel_budget = OtelSegmentBudget(
        total_segment_bytes=otel_total,
        alignment=otel_align,
        signals_bytes=o_sig,
        metrics_bytes=o_met,
        carriers_bytes=o_car,
        export_bytes=o_exp,
        lifecycle_bytes=o_lc,
        shutdown_bytes=o_sd,
    )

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
    var asgi_cap = AsgiHostCapacities(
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
        enable_websockets=False,
        enable_lifespan=False,
    )
    var asgi_floor = query_rust_demand(tokio_cfg, asgi_cap)
    var asgi_align = max(64, asgi_floor.required_alignment)
    var a_hm = asgi_floor.min_host_meta_bytes + 512 * 1024
    var a_tk = asgi_floor.min_tokio_bytes + 128 * 1024
    var a_rq = asgi_floor.min_requests_bytes + 256 * 1024
    var a_bd = asgi_floor.min_bodies_bytes + 256 * 1024
    var a_ws = asgi_floor.min_websocket_bytes + 64 * 1024
    var a_br = asgi_floor.min_bridge_bytes + 64 * 1024
    var rust_total = a_hm + a_tk + a_rq + a_bd + a_ws + a_br + 1024 * 1024
    var asgi_budget = AsgiRustSegmentBudget(
        total_segment_bytes=rust_total,
        alignment=asgi_align,
        host_meta_bytes=a_hm,
        tokio_bytes=a_tk,
        requests_bytes=a_rq,
        bodies_bytes=a_bd,
        websocket_bytes=a_ws,
        bridge_bytes=a_br,
        optional_process_bytes=0,
    )

    # 2. ONE root MemoryPlan carved into 5 disjoint regions!
    var root_align = max(otel_align, asgi_align)
    var otel_seg_cap = otel_total + 256 * 1024
    var rust_seg_cap = rust_total + 1024 * 1024
    var plan = MemoryPlan(
        otel_seg_cap + rust_seg_cap + 24 * 1024 * 1024, alignment=root_align
    )
    var otel_reg = plan.partition(
        Partition[_OtelSeg](1, otel_seg_cap, alignment=otel_align)
    )
    var rust_reg = plan.partition(
        Partition[_RustSeg](1, rust_seg_cap, alignment=asgi_align)
    )
    var driver_reg = plan.partition(
        Partition[_DriverSeg](1024, 4096, alignment=64)
    )
    var payload_reg = plan.partition(
        Partition[_PayloadSeg](128, 4096, alignment=64)
    )
    var cleanup_reg = plan.partition(
        Partition[_CleanupSeg](256, 4096, alignment=64)
    )
    var sealed = plan^.seal()

    var otel_mem = otel_reg.select(RegionKey[_OtelSeg]()).try_clone()
    var rust_mem = rust_reg.select(RegionKey[_RustSeg]()).try_clone()
    var driver_mem = driver_reg.select(RegionKey[_DriverSeg]()).try_clone()
    var payload_mem = payload_reg.select(RegionKey[_PayloadSeg]()).try_clone()
    var cleanup_mem = cleanup_reg.select(RegionKey[_CleanupSeg]()).try_clone()

    var otel_alloc = RegionAllocator(otel_mem)
    var rust_alloc = RegionAllocator(rust_mem)
    var payload_alloc = RegionAllocator(payload_mem)

    # 3. Prepare OTel providers inside `Region[OtelSeg]` BEFORE starting `AsgiServer`!
    var otel_limits = OtelExportLimits(
        traces=StaticBatchLimits[32, 8, 2048, 100]().to_limits(),
        logs=StaticBatchLimits[32, 8, 2048, 100]().to_limits(),
        metric_interval_ms=UInt64(60_000),
        shutdown_budget_ms=UInt64(5_000),
        max_export_timeout_ms=UInt64(5_000),
        native_access=64,
        metric_series_limit=64,
        metrics_per_export=32,
        max_concurrent_exports=1,
        max_events_per_span=UInt32(64),
        max_attributes_per_span=UInt32(64),
        max_links_per_span=UInt32(16),
        max_attributes_per_event=UInt32(32),
        max_attributes_per_link=UInt32(32),
        log_nesting=UInt8(4),
        temporality=OTEL_TEMPORALITY_CUMULATIVE,
        log_routing=OTEL_LOG_ROUTING_EFFECT_ONLY,
        flush_before_shutdown=True,
        provider_mode=OTEL_PROVIDER_IN_MEMORY,
        span_level=OTEL_SPAN_LEVEL_INFO,
    )
    var providers = OtelProviders.prepare_in_memory(
        otel_alloc,
        driver_mem,
        otel_budget,
        otel_cap,
        otel_limits,
        scope_name="asgi.mojo.otel",
        service_name="mojo-asgi-cafe",
    )

    var rt = AsgiTokioRuntime.prepare(
        rust_alloc, driver_mem, asgi_budget, tokio_cfg
    )
    var obs = (
        driver_mem.reserve[_OtelAsgiObservations]()
        .initialize(_OtelAsgiObservations())
        .share()
    )
    var cancel = RunCancellation.prepare(driver_mem)

    # 4. Install untouched `effect_otel::server::RequestHooks` onto `AsgiExtensions`!
    var exts = AsgiExtensions.create(driver_mem)
    var otel_hook = install_otel_hook(
        exts, providers, span_prefix="cafe.http", emit_completion_logs=True
    )

    var c = EffectConstruction[AsgiError, _HostEnv](
        driver_mem.try_clone(), _on_mem
    )
    var app = (
        Effect[NoneType, AsgiError, _HostEnv]
        .succeed[_on_mem](NoneType(), c.memory())
        .flat_map_with_storage[Int, NoneType, _app_dispatch](c, 0)
    )
    var policy = AsgiPolicy[AsgiError, _HostEnv](
        HostPolicy(UInt32(2000), False, False), _id_err, _on_err, None
    )
    var server = (
        AsgiServer[AsgiError, _HostEnv]("127.0.0.1:0", asgi_cap, policy, app^)
        .with_extensions(exts^)
        .with_fast_sync[_fast_sync_handler]()
    )
    var prog = server^.with_host[Int32, _use_live_host, _on_mem](c)
    var env = _HostEnv(
        driver_mem.try_clone(),
        cleanup_mem.try_clone(),
        rust_alloc^,
        payload_alloc^,
        rt^,
        cancel^,
        None,
        obs.try_clone(),
    )

    # 5. Run live ASGI host, execute Tier-1 fast_sync + Tier-2 async probes, and drain host!
    var exit = run_effect_exit(prog^, env^)
    assert_true(exit.is_success())
    var probe_rc: Int32
    try:
        probe_rc = exit^.take()
    except reason:
        _ = reason^
        raise Error("expected success exit in test_otel_asgi")
    assert_equal(probe_rc, Int32(0))

    # Verify BOTH Tier-1 fast_sync AND Tier-2 async observed EXT_OTEL_CONTEXT!
    assert_equal(Int(obs.value().fast_hits.load()), 1)
    assert_equal(Int(obs.value().async_hits.load()), 1)
    assert_equal(Int(obs.value().trace_matched.load()), 2)
    assert_equal(Int(obs.value().parent_matched.load()), 2)
    assert_equal(Int(obs.value().baggage_matched.load()), 2)

    # Verify `RequestHooks` `on_exit` / `observe_completion` observed both requests!
    var asgi_stats = otel_hook.stats()
    assert_equal(Int(asgi_stats.requests_traced), 2)
    assert_equal(Int(asgi_stats.completions_observed), 2)
    assert_equal(Int(asgi_stats.committed_completions), 2)
    assert_equal(Int(asgi_stats.failed_completions), 0)
    assert_equal(Int(asgi_stats.cleanup_failed_completions), 0)
    assert_equal(Int(asgi_stats.elapsed_observed), 2)
    assert_equal(asgi_stats.last_trace_id.to_hex(), String(EXPECTED_TRACE_HEX))

    # 6. NOW close OTel providers AFTER ASGI host has drained -> ordered Logs->Traces->Metrics!
    var lc_report = providers.close(True)
    assert_true(lc_report.is_clean())
    assert_equal(lc_report.shutdown_order[0], OTEL_SIGNAL_LOGS)
    assert_equal(lc_report.shutdown_order[1], OTEL_SIGNAL_TRACES)
    assert_equal(lc_report.shutdown_order[2], OTEL_SIGNAL_METRICS)
    assert_equal(lc_report.shutdown_order[3], OTEL_SIGNAL_NONE)

    var im_stats = providers.in_memory_stats()
    assert_equal(Int(im_stats.finished_spans), 2)
    assert_equal(Int(im_stats.exported_log_records), 2)
    assert_equal(Int(im_stats.logs_with_trace_id), 2)

    # 7. Destroy every handle and assert ZERO leaked active slots across ALL 5 segments!
    _ = c^
    _ = obs^
    _ = otel_hook^
    _ = providers^
    _ = otel_alloc^
    assert_equal(otel_mem.usage().active, 0)
    assert_equal(rust_mem.usage().active, 0)
    assert_equal(driver_mem.usage().active, 0)
    assert_equal(payload_mem.usage().active, 0)
    assert_equal(cleanup_mem.usage().active, 0)
    _ = sealed^
    print("PASS: test_otel_asgi")
