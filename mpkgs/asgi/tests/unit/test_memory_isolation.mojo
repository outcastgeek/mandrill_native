"""Unit tests: comptime blueprint proofs, dedicated-segment isolation, 0-leak teardown, and 0%-CPU Tokio runner."""

from std.ffi import c_size_t
from std.testing import assert_equal, assert_false, assert_true
from effect import (
    CACHE_LINE_ALIGNMENT,
    Effect,
    EffectConstruction,
    MemoryError,
    MemoryPlan,
    Partition,
    PreparedMemory,
    RegionAllocator,
    RegionKey,
)
from effect.core.capture import UnsafeAuditedCapture
from asgi import (
    ASGI_PROTOCOL_HTTP1_AND_HTTP2,
    ASGI_TOKIO_MIN_WORKER_THREADS,
    AsgiBytes,
    AsgiComptimeDemand,
    AsgiError,
    AsgiErrorKind,
    AsgiHostCapacities,
    AsgiProgramAllocatorUsage,
    AsgiRustSegmentBudget,
    AsgiTokioConfig,
    AsgiTokioRuntime,
    BodyStatus,
    CAsgiProgramAllocatorUsage,
    HasTokioRuntime,
    HttpStatus,
    MemoryBudgetBlueprint,
    ProgramBudgetProof,
    ProtocolSpec,
    SegmentDecl,
    StaticHeader,
    StaticMethod,
    asgi_tokio_blocking,
    asgi_tokio_sleep,
    assert_c_abi_layouts,
    comptime_assert_asgi_budget,
    comptime_query_asgi_demand,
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


struct _ComputeSeg:
    pass


struct _AppSeg:
    pass


struct _IsoEnv(HasTokioRuntime, UnsafeAuditedCapture):
    var work: PreparedMemory
    var rt: AsgiTokioRuntime

    @staticmethod
    def audit_capture():
        pass

    def __init__(out self, var work: PreparedMemory, var rt: AsgiTokioRuntime):
        self.work = work^
        self.rt = rt^

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.work

    def tokio_runtime(ref self) -> ref[self] AsgiTokioRuntime:
        return self.rt


def _on_mem(err: MemoryError) -> AsgiError:
    return AsgiError.from_memory(err)


def _id_err(err: AsgiError) -> AsgiError:
    return err


def _blocking_job_77(ctx: c_size_t) abi(.c) -> Int32:
    return Int32(77)


def _after_sleep(
    cap: Int, var ignored: NoneType, mut env: _IsoEnv
) -> Effect[Int32, AsgiError, _IsoEnv]:
    try:
        var c = EffectConstruction[AsgiError, _IsoEnv](
            env.memory().try_clone(), _on_mem
        )
        return asgi_tokio_blocking[AsgiError, _IsoEnv](
            c, _id_err, c_size_t(0), _blocking_job_77
        )
    except err:
        return Effect[Int32, AsgiError, _IsoEnv].refused(err^, _on_mem)


def test_comptime_validators_and_abi_lock():
    assert_c_abi_layouts()
    _ = StaticHeader["content-type", "application/json"]()
    _ = StaticHeader["x-asgi-trace", "v1-ok"]()
    _ = HttpStatus[204]()
    _ = BodyStatus[200]()
    _ = StaticMethod["GET"]()
    _ = ProtocolSpec[ASGI_PROTOCOL_HTTP1_AND_HTTP2, UInt32(5000), True, True]()
    _ = ProtocolSpec[UInt8(2), UInt32(0), False, True]()

    comptime Blueprint = MemoryBudgetBlueprint[
        512 * 1024 * 1024,
        CACHE_LINE_ALIGNMENT,
        _RustSeg,
        128 * 1024 * 1024,
        _DriverSeg,
        64 * 1024 * 1024,
        _PayloadSeg,
        128 * 1024 * 1024,
        _CleanupSeg,
        32 * 1024 * 1024,
        _ComputeSeg,
        64 * 1024 * 1024,
        _AppSeg,
        64 * 1024 * 1024,
    ]
    _ = Blueprint()
    Blueprint.verify_driver_slot_layout[
        AsgiError, _IsoEnv, 4096, CACHE_LINE_ALIGNMENT
    ]()
    Blueprint.verify_rust_subpartitions[
        64 * 1024 * 1024,
        8 * 1024 * 1024,
        16 * 1024 * 1024,
        24 * 1024 * 1024,
        8 * 1024 * 1024,
        6 * 1024 * 1024,
        0,
    ]()
    comptime Proof = ProgramBudgetProof[
        512 * 1024 * 1024,
        CACHE_LINE_ALIGNMENT,
        Tuple[
            SegmentDecl[_RustSeg, 128 * 1024 * 1024],
            SegmentDecl[_DriverSeg, 64 * 1024 * 1024],
            SegmentDecl[_PayloadSeg, 128 * 1024 * 1024],
            SegmentDecl[_CleanupSeg, 32 * 1024 * 1024],
        ],
    ]
    _ = Proof()


def test_mojo_segment_isolation_and_bytes_reclamation() raises:
    # Single root MemoryPlan with physically disjoint Payload, Driver, and Cleanup segments.
    var plan = MemoryPlan(4 * 1024 * 1024, alignment=CACHE_LINE_ALIGNMENT)
    var driver_reg = plan.partition(
        Partition[_DriverSeg](64, 4096, alignment=CACHE_LINE_ALIGNMENT)
    )
    var payload_reg = plan.partition(
        Partition[_PayloadSeg](4, 4096, alignment=CACHE_LINE_ALIGNMENT)
    )
    var cleanup_reg = plan.partition(
        Partition[_CleanupSeg](16, 4096, alignment=CACHE_LINE_ALIGNMENT)
    )
    var sealed = plan^.seal()

    var driver_mem = driver_reg.select(RegionKey[_DriverSeg]()).try_clone()
    var payload_mem = payload_reg.select(RegionKey[_PayloadSeg]()).try_clone()
    var cleanup_mem = cleanup_reg.select(RegionKey[_CleanupSeg]()).try_clone()
    var payload_alloc = RegionAllocator(payload_mem)

    # Exhaust all 4 slots of AsgiPayloadSegment!
    var a0 = payload_alloc.allocate_bytes(1024, CACHE_LINE_ALIGNMENT)
    var a1 = payload_alloc.allocate_bytes(1024, CACHE_LINE_ALIGNMENT)
    var a2 = payload_alloc.allocate_bytes(1024, CACHE_LINE_ALIGNMENT)
    var a3 = payload_alloc.allocate_bytes(1024, CACHE_LINE_ALIGNMENT)
    var refused = False
    try:
        _ = payload_alloc.allocate_bytes(1024, CACHE_LINE_ALIGNMENT)
    except:
        refused = True
    assert_true(refused)
    assert_true(payload_mem.usage().refusals >= 1)

    # Sibling segments MUST remain completely unaffected!
    assert_equal(driver_mem.usage().refusals, 0)
    assert_equal(cleanup_mem.usage().refusals, 0)
    var drv_slot = driver_mem.reserve[Int]().initialize(123)
    var cln_slot = cleanup_mem.reserve[Int]().initialize(456)
    assert_equal(drv_slot.value(), 123)
    assert_equal(cln_slot.value(), 456)
    _ = drv_slot^
    _ = cln_slot^

    # Release all 4 payload allocations -> active count returns to 0.
    _ = a0^
    _ = a1^
    _ = a2^
    _ = a3^
    assert_equal(payload_mem.usage().active, 0)

    # Test AsgiBytes zero-copy wrapping and clean drop reclamation.
    var buf = payload_alloc.allocate_bytes(5, 1)
    buf.set(0, UInt8(ord("h")))
    buf.set(1, UInt8(ord("e")))
    buf.set(2, UInt8(ord("l")))
    buf.set(3, UInt8(ord("l")))
    buf.set(4, UInt8(ord("o")))
    var owned_bytes = AsgiBytes.from_allocation(payload_alloc, buf^)
    assert_true(owned_bytes.equals_static("hello"))
    assert_true(payload_mem.usage().active >= 2)  # payload + pinned box
    _ = owned_bytes^
    assert_equal(payload_mem.usage().active, 0)
    assert_equal(driver_mem.usage().active, 0)
    assert_equal(cleanup_mem.usage().active, 0)
    _ = sealed^


def test_rust_segment_lifecycle_and_outer_tokio_runner() raises:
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
        max_connections=UInt32(8),
        max_concurrent_requests=UInt32(8),
        max_queued_requests=UInt32(4),
        queue_wait_ms=UInt32(500),
        body_frames_per_request=UInt32(4),
        max_body_chunk_bytes=UInt32(16384),
        native_byte_buffers=UInt32(8),
        native_bytes_per_buffer=UInt32(8192),
        max_response_header_fields=UInt32(16),
        max_response_header_bytes=UInt32(2048),
        max_ws_connections=UInt32(2),
        ws_max_message_bytes=UInt32(16384),
        ws_read_buffer_bytes=UInt32(8192),
        ws_write_buffer_bytes=UInt32(8192),
        ws_max_write_buffer_bytes=UInt32(16384),
        ws_max_frame_bytes=UInt32(8192),
        max_scope_extensions=UInt32(4),
        drain_timeout_ms=UInt32(1000),
        http1_header_timeout_ms=UInt32(5000),
        idle_timeout_ms=UInt32(10000),
        protocols=ASGI_PROTOCOL_HTTP1_AND_HTTP2,
        enable_websockets=True,
        enable_lifespan=True,
    )
    var floor = query_rust_demand(tokio_cfg, cap)
    assert_true(floor.min_total_bytes > 0)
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
    var root_bytes = rust_seg_cap + 8 * 1024 * 1024
    var plan = MemoryPlan(root_bytes, alignment=align)
    var rust_reg = plan.partition(
        Partition[_RustSeg](1, rust_seg_cap, alignment=align)
    )
    var driver_reg = plan.partition(
        Partition[_DriverSeg](256, 4096, alignment=CACHE_LINE_ALIGNMENT)
    )
    var sealed = plan^.seal()

    var rust_mem = rust_reg.select(RegionKey[_RustSeg]()).try_clone()
    var driver_mem = driver_reg.select(RegionKey[_DriverSeg]()).try_clone()
    var rust_alloc = RegionAllocator(rust_mem)

    assert_equal(rust_mem.usage().active, 0)
    var rt = AsgiTokioRuntime.prepare(rust_alloc, driver_mem, budget, tokio_cfg)
    # Rust segment backing is physically charged inside consumer's RustSeg!
    assert_equal(rust_mem.usage().active, 1)

    var report = rt.memory_report()
    assert_true(report.committed_bytes >= rust_total)
    assert_true(report.tokio.capacity_bytes >= tokio_b)
    assert_true(report.bridge.capacity_bytes >= bridge_b)
    assert_equal(report.process.capacity_bytes, 0)

    # Drive composed Effect (Tokio sleep 15ms -> Tokio blocking job -> 77) at 0% idle CPU!
    var c = EffectConstruction[AsgiError, _IsoEnv](
        driver_mem.try_clone(), _on_mem
    )
    var prog = asgi_tokio_sleep[AsgiError, _IsoEnv](
        c, _id_err, UInt64(15)
    ).flat_map_with_storage[Int, Int32, _after_sleep](c, 0)
    var env = _IsoEnv(driver_mem.try_clone(), rt^)
    var exit = run_effect_exit(prog^, env^)
    assert_true(exit.is_success())
    var val: Int32
    try:
        val = exit^.take()
    except reason:
        _ = reason^
        raise Error("expected success exit")
    assert_equal(val, Int32(77))

    # Every single slot in BOTH RustSeg and DriverSeg must be returned!
    assert_equal(rust_mem.usage().active, 0)
    assert_equal(driver_mem.usage().active, 0)
    _ = sealed^


def test_tokio_config_rejection_and_program_allocator_types() raises:
    var valid_cfg = AsgiTokioConfig(
        worker_threads=ASGI_TOKIO_MIN_WORKER_THREADS,
        max_blocking_threads=UInt32(2),
        task_admission_limit=UInt32(16),
        blocking_admission_limit=UInt32(4),
        prepared_timers=UInt32(0),
        install_os_signal_cancel=False,
        diag_entries=UInt32(64),
        diag_messages=UInt32(64),
        diag_bytes_per_message=UInt32(256),
        diag_snapshots=UInt32(2),
    )
    assert_true(valid_cfg.is_valid())
    var cap = AsgiHostCapacities(
        max_connections=UInt32(8),
        max_concurrent_requests=UInt32(8),
        max_queued_requests=UInt32(4),
        queue_wait_ms=UInt32(500),
        body_frames_per_request=UInt32(4),
        max_body_chunk_bytes=UInt32(16384),
        native_byte_buffers=UInt32(8),
        native_bytes_per_buffer=UInt32(8192),
        max_response_header_fields=UInt32(16),
        max_response_header_bytes=UInt32(2048),
        max_ws_connections=UInt32(2),
        ws_max_message_bytes=UInt32(16384),
        ws_read_buffer_bytes=UInt32(8192),
        ws_write_buffer_bytes=UInt32(8192),
        ws_max_write_buffer_bytes=UInt32(16384),
        ws_max_frame_bytes=UInt32(8192),
        max_scope_extensions=UInt32(4),
        drain_timeout_ms=UInt32(1000),
        http1_header_timeout_ms=UInt32(5000),
        idle_timeout_ms=UInt32(10000),
        protocols=ASGI_PROTOCOL_HTTP1_AND_HTTP2,
        enable_websockets=True,
        enable_lifespan=True,
    )
    var floor = query_rust_demand(valid_cfg, cap)

    # Zero diag_* or worker_threads < MIN_WORKER_THREADS must fail with Config (no hidden defaults).
    var bad_workers = valid_cfg
    bad_workers.worker_threads = UInt32(1)
    assert_false(bad_workers.is_valid())
    var bad_entries = valid_cfg
    bad_entries.diag_entries = UInt32(0)
    assert_false(bad_entries.is_valid())
    var bad_msgs = valid_cfg
    bad_msgs.diag_messages = UInt32(0)
    assert_false(bad_msgs.is_valid())
    var bad_bytes = valid_cfg
    bad_bytes.diag_bytes_per_message = UInt32(0)
    assert_false(bad_bytes.is_valid())
    var bad_snaps = valid_cfg
    bad_snaps.diag_snapshots = UInt32(0)
    assert_false(bad_snaps.is_valid())

    var rejected_count = 0
    for idx in range(5):
        var cfg = bad_workers
        if idx == 1:
            cfg = bad_entries
        elif idx == 2:
            cfg = bad_msgs
        elif idx == 3:
            cfg = bad_bytes
        elif idx == 4:
            cfg = bad_snaps
        try:
            _ = query_rust_demand(cfg, cap)
        except err:
            if err.is_config():
                rejected_count += 1
    assert_equal(rejected_count, 5)

    # Negative optional_process_bytes must be rejected by validate_budget.
    var valid_budget = AsgiRustSegmentBudget(
        total_segment_bytes=floor.min_total_bytes + 1024 * 1024,
        alignment=max(CACHE_LINE_ALIGNMENT, floor.required_alignment),
        host_meta_bytes=floor.min_host_meta_bytes,
        tokio_bytes=floor.min_tokio_bytes,
        requests_bytes=floor.min_requests_bytes,
        bodies_bytes=floor.min_bodies_bytes,
        websocket_bytes=floor.min_websocket_bytes,
        bridge_bytes=floor.min_bridge_bytes,
        optional_process_bytes=0,
    )
    var bad_budget = valid_budget
    bad_budget.optional_process_bytes = -64
    var budget_err = floor.validate_budget(bad_budget)
    var budget_err_is_config = False
    if case .some(err) = budget_err:
        budget_err_is_config = err.is_config()
    assert_true(budget_err_is_config)

    # Verify AsgiTokioRuntime.prepare rejects invalid config and negative budget with zero leaked slots.
    var plan = MemoryPlan(2 * 1024 * 1024, alignment=CACHE_LINE_ALIGNMENT)
    var rust_reg = plan.partition(
        Partition[_RustSeg](1, 1024 * 1024, alignment=CACHE_LINE_ALIGNMENT)
    )
    var driver_reg = plan.partition(
        Partition[_DriverSeg](32, 4096, alignment=CACHE_LINE_ALIGNMENT)
    )
    var sealed = plan^.seal()
    var rust_mem = rust_reg.select(RegionKey[_RustSeg]()).try_clone()
    var driver_mem = driver_reg.select(RegionKey[_DriverSeg]()).try_clone()
    var rust_alloc = RegionAllocator(rust_mem)
    var bad_cfg_rejected = False
    try:
        _ = AsgiTokioRuntime.prepare(
            rust_alloc, driver_mem, valid_budget, bad_entries
        )
    except err:
        bad_cfg_rejected = err.is_config()
    assert_true(bad_cfg_rejected)
    var bad_budget_rejected = False
    try:
        _ = AsgiTokioRuntime.prepare(
            rust_alloc, driver_mem, bad_budget, valid_cfg
        )
    except err:
        bad_budget_rejected = err.is_config()
    assert_true(bad_budget_rejected)
    assert_equal(rust_mem.usage().active, 0)
    assert_equal(driver_mem.usage().active, 0)
    _ = sealed^

    # Verify CAsgiProgramAllocatorUsage C-ABI layout mapping.
    var raw_usage = CAsgiProgramAllocatorUsage(
        c_size_t(10),
        c_size_t(1),
        c_size_t(8),
        c_size_t(4096),
        c_size_t(8192),
        c_size_t(65536),
        c_size_t(1048576),
    )
    var usage = AsgiProgramAllocatorUsage.from_c(raw_usage)
    assert_equal(usage.allocation_calls, 10)
    assert_equal(usage.refused_calls, 1)
    assert_equal(usage.deallocation_calls, 8)
    assert_equal(usage.live_payload_bytes, 4096)
    assert_equal(usage.high_water_payload_bytes, 8192)
    assert_equal(usage.bootstrap_reserved_bytes, 65536)
    assert_equal(usage.process_reserved_bytes, 1048576)


def test_comptime_rust_demand_matches_runtime() raises:
    comptime TOKIO_CFG = AsgiTokioConfig(
        worker_threads=ASGI_TOKIO_MIN_WORKER_THREADS,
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
    comptime HOST_CAPS = AsgiHostCapacities(
        max_connections=UInt32(8),
        max_concurrent_requests=UInt32(8),
        max_queued_requests=UInt32(4),
        queue_wait_ms=UInt32(500),
        body_frames_per_request=UInt32(4),
        max_body_chunk_bytes=UInt32(16384),
        native_byte_buffers=UInt32(8),
        native_bytes_per_buffer=UInt32(8192),
        max_response_header_fields=UInt32(16),
        max_response_header_bytes=UInt32(2048),
        max_ws_connections=UInt32(2),
        ws_max_message_bytes=UInt32(16384),
        ws_read_buffer_bytes=UInt32(8192),
        ws_write_buffer_bytes=UInt32(8192),
        ws_max_write_buffer_bytes=UInt32(16384),
        ws_max_frame_bytes=UInt32(8192),
        max_scope_extensions=UInt32(4),
        drain_timeout_ms=UInt32(1000),
        http1_header_timeout_ms=UInt32(5000),
        idle_timeout_ms=UInt32(10000),
        protocols=ASGI_PROTOCOL_HTTP1_AND_HTTP2,
        enable_websockets=True,
        enable_lifespan=True,
    )
    comptime ct_floor: AsgiComptimeDemand = comptime_query_asgi_demand[
        TOKIO_CFG, HOST_CAPS
    ]()
    comptime assert ct_floor.min_total_bytes > 0
    comptime assert ct_floor.required_align > 0
    comptime_assert_asgi_budget[
        TOKIO_CFG,
        HOST_CAPS,
        ct_floor.min_total_bytes,
        max(CACHE_LINE_ALIGNMENT, ct_floor.required_align),
    ]()

    var rt_floor = query_rust_demand(TOKIO_CFG, HOST_CAPS)
    assert_equal(ct_floor.min_total_bytes, rt_floor.min_total_bytes)
    assert_equal(ct_floor.required_align, rt_floor.required_alignment)
    assert_equal(AsgiError.memory_budget().kind, AsgiErrorKind.memory_budget)


def main() raises:
    test_comptime_validators_and_abi_lock()
    test_comptime_rust_demand_matches_runtime()
    test_mojo_segment_isolation_and_bytes_reclamation()
    test_rust_segment_lifecycle_and_outer_tokio_runner()
    test_tokio_config_rejection_and_program_allocator_types()
    print("PASS: test_memory_isolation")
