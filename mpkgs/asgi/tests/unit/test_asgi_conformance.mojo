"""Mojo-side ASGI 3.0 conformance test: UTF-8 decoding, full AsgiScope fields, HeaderBuf[32],
WebSocket subprotocols + disconnect_reason(), 1-FFI fast_sync count, and 0 leaked slots."""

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
    ASGI_PENDING,
    ASGI_PROTOCOL_HTTP1_AND_HTTP2,
    AsgiBytes,
    AsgiConnection,
    AsgiError,
    AsgiEvent,
    AsgiHost,
    AsgiHostCapacities,
    AsgiPolicy,
    AsgiQuickReply,
    AsgiRustSegmentBudget,
    AsgiScope,
    AsgiServer,
    AsgiTokioConfig,
    AsgiTokioRuntime,
    CAsgiQuickReply,
    HasAsgiHostMemory,
    HasAsgiPayloadMemory,
    HasAsgiRequest,
    HasAsgiRequestBinding,
    HasTokioRuntime,
    HeaderBuf,
    HostPolicy,
    HttpResponseHandle,
    StaticHeader,
    WS_CLOSED,
    WS_OPEN,
    WsSessionHandle,
    asgi_receive,
    asgi_send_http_complete,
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


struct _ConfState(Movable, UnsafeAuditedCapture):
    var fast_sync_hits: Atomic[Int64]
    var effect_http_hits: Atomic[Int64]
    var ws_subproto_ok: Atomic[Int64]
    var ws_utf8_text_ok: Atomic[Int64]
    var ws_close_code: Atomic[Int64]
    var ws_close_reason_ok: Atomic[Int64]

    @staticmethod
    def audit_capture():
        pass

    def __init__(out self):
        self.fast_sync_hits = Atomic[Int64](0)
        self.effect_http_hits = Atomic[Int64](0)
        self.ws_subproto_ok = Atomic[Int64](0)
        self.ws_utf8_text_ok = Atomic[Int64](0)
        self.ws_close_code = Atomic[Int64](0)
        self.ws_close_reason_ok = Atomic[Int64](0)


struct _ConfServices(Movable, UnsafeAuditedCapture):
    var driver_mem: PreparedMemory
    var cleanup_mem: PreparedMemory
    var rust_alloc: RegionAllocator
    var payload_alloc: RegionAllocator
    var rt: AsgiTokioRuntime
    var state: SharedSlot[_ConfState]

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
        var state: SharedSlot[_ConfState],
    ):
        self.driver_mem = driver_mem^
        self.cleanup_mem = cleanup_mem^
        self.rust_alloc = rust_alloc^
        self.payload_alloc = payload_alloc^
        self.rt = rt^
        self.state = state^


struct _ConfEnv(
    HasAsgiHostMemory,
    HasAsgiPayloadMemory,
    HasAsgiRequest,
    HasAsgiRequestBinding,
    HasCancellation,
    HasTokioRuntime,
    UnsafeAuditedCapture,
):
    comptime SharedServices = SharedSlot[_ConfServices]

    var services: SharedSlot[_ConfServices]
    var cancel: RunCancellation
    var conn: Optional[AsgiConnection]

    @staticmethod
    def audit_capture():
        pass

    def __init__(
        out self,
        var services: SharedSlot[_ConfServices],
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

    def tokio_runtime(ref self) -> ref[self] AsgiTokioRuntime:
        return Pointer[AsgiTokioRuntime, origin_of(self)](
            unsafe_from_address=Int(Pointer(to=self.services.value().rt))
        )[]

    def state_slot(ref self) -> ref[self] SharedSlot[_ConfState]:
        return Pointer[SharedSlot[_ConfState], origin_of(self)](
            unsafe_from_address=Int(Pointer(to=self.services.value().state))
        )[]

    def cancellation(ref self) -> ref[self] RunCancellation:
        return self.cancel

    def asgi_connection(self) -> Optional[AsgiConnection]:
        return self.conn

    def snapshot_host_services(
        self,
    ) raises MemoryError -> SharedSlot[_ConfServices]:
        return self.services.try_clone()

    @staticmethod
    def bind_request(
        services: SharedSlot[_ConfServices],
        var connection: AsgiConnection,
        var cancel: RunCancellation,
    ) raises MemoryError -> Self:
        return Self(services.try_clone(), cancel^, connection)


def _on_mem(err: MemoryError) -> AsgiError:
    return AsgiError.from_memory(err)


def _id_err(err: AsgiError) -> AsgiError:
    return err


def _drop_http_done(
    cap: Int, var done: HttpResponseHandle[3, False, True]
) -> NoneType:
    return None


def _drop_ws_closed(cap: Int, var done: WsSessionHandle[WS_CLOSED]) -> NoneType:
    return None


def _on_err(
    var err: AsgiError, c: EffectConstruction[AsgiError, _ConfEnv]
) -> Effect[NoneType, AsgiError, _ConfEnv]:
    try:
        var mem = c.memory().try_clone()
        return Effect[NoneType, AsgiError, _ConfEnv].succeed[_on_mem](
            NoneType(), mem
        )
    except mem_err:
        return Effect[NoneType, AsgiError, _ConfEnv].refused(mem_err^, _on_mem)


def _conf_fast_sync(
    scope: AsgiScope,
    services: SharedSlot[_ConfServices],
    mut reply: CAsgiQuickReply,
) -> Int32:
    """Handle `/fast` and UTF-8 scope inspection in 1 FFI call without touching Effect driver.
    """
    ref svc = services.value()
    if scope.path_equals("/fast"):
        _ = svc.state._unsafe_mut_pointer()[].fast_sync_hits.fetch_add(1)
        return AsgiQuickReply.write_static[200, "text/plain"](
            reply, "fast-1ffi"
        )
    if scope.path_starts_with("/caf"):
        _ = svc.state._unsafe_mut_pointer()[].fast_sync_hits.fetch_add(1)
        var summary = (
            String("ver=")
            + String(scope.asgi_version())
            + String("|spec=")
            + String(scope.asgi_spec_version())
            + String("|scheme=")
            + scope.scheme_string()
            + String("|root=")
            + scope.root_path_string()
            + String("|path=")
            + scope.path_string()
            + String("|raw=")
            + scope.raw_path_string()
            + String("|q=")
            + scope.query_string()
            + String("|chost=")
            + scope.client_host_string()
            + String("|shost=")
            + scope.server_host_string()
        )
        try:
            var owned = AsgiBytes.copy_from_bytes(
                svc.payload_alloc, summary.as_bytes()
            )
            return AsgiQuickReply.write_bytes[200, "text/plain; charset=utf-8"](
                reply, owned^
            )
        except:
            return ASGI_PENDING
    return ASGI_PENDING


def _ws_after_msg2(
    cap: Int, var ev: AsgiEvent, mut env: _ConfEnv
) -> Effect[NoneType, AsgiError, _ConfEnv]:
    try:
        var c = EffectConstruction[AsgiError, _ConfEnv](
            env.memory().try_clone(), _on_mem
        )
        if ev.is_ws_disconnect():
            _ = (
                env.state_slot()
                ._unsafe_mut_pointer()[]
                .ws_close_code.store(Int64(Int(ev.close_code)))
            )
            if ev.disconnect_reason() == "bye 🦀":
                _ = (
                    env.state_slot()
                    ._unsafe_mut_pointer()[]
                    .ws_close_reason_ok.store(1)
                )
        return Effect[NoneType, AsgiError, _ConfEnv].succeed[_on_mem](
            NoneType(), c.memory()
        )
    except err:
        return Effect[NoneType, AsgiError, _ConfEnv].refused(err^, _on_mem)


def _ws_after_msg1(
    cap: Int, var ev: AsgiEvent, mut env: _ConfEnv
) -> Effect[NoneType, AsgiError, _ConfEnv]:
    try:
        var c = EffectConstruction[AsgiError, _ConfEnv](
            env.memory().try_clone(), _on_mem
        )
        if ev.is_ws_text():
            if ev.payload.to_utf8_string() == "café 🦀":
                _ = (
                    env.state_slot()
                    ._unsafe_mut_pointer()[]
                    .ws_utf8_text_ok.store(1)
                )
        return asgi_receive[AsgiError, _ConfEnv](
            c, _id_err
        ).flat_map_with_storage[Int, NoneType, _ws_after_msg2](c, 0)
    except err:
        return Effect[NoneType, AsgiError, _ConfEnv].refused(err^, _on_mem)


def _ws_after_accept(
    cap: Int, var open_ws: WsSessionHandle[WS_OPEN], mut env: _ConfEnv
) -> Effect[NoneType, AsgiError, _ConfEnv]:
    _ = open_ws^
    try:
        var c = EffectConstruction[AsgiError, _ConfEnv](
            env.memory().try_clone(), _on_mem
        )
        return asgi_receive[AsgiError, _ConfEnv](
            c, _id_err
        ).flat_map_with_storage[Int, NoneType, _ws_after_msg1](c, 0)
    except err:
        return Effect[NoneType, AsgiError, _ConfEnv].refused(err^, _on_mem)


def _ws_after_connect(
    cap: Int, var ev: AsgiEvent, mut env: _ConfEnv
) -> Effect[NoneType, AsgiError, _ConfEnv]:
    try:
        var c = EffectConstruction[AsgiError, _ConfEnv](
            env.memory().try_clone(), _on_mem
        )
        guard case .some(conn) = env.asgi_connection() else:
            return Effect[NoneType, AsgiError, _ConfEnv].succeed[_on_mem](
                NoneType(), c.memory()
            )
        var scope = conn.scope()
        var sub_ok = (
            scope.subprotocol_count() == 2
            and scope.has_subprotocol("alpha")
            and scope.has_subprotocol("chat.v2")
        )
        if case .some(second) = scope.subprotocol_at(1):
            if second != "chat.v2":
                sub_ok = False
        else:
            sub_ok = False
        if sub_ok and scope.scheme_equals("ws"):
            _ = env.state_slot()._unsafe_mut_pointer()[].ws_subproto_ok.store(1)
        return (
            WsSessionHandle.begin(conn)
            .accept[AsgiError, _ConfEnv](c, _id_err, "chat.v2")
            .flat_map_with_storage[Int, NoneType, _ws_after_accept](c, 0)
        )
    except err:
        return Effect[NoneType, AsgiError, _ConfEnv].refused(err^, _on_mem)


def _conf_dispatch(
    cap: Int, var ignored: NoneType, mut env: _ConfEnv
) -> Effect[NoneType, AsgiError, _ConfEnv]:
    try:
        var c = EffectConstruction[AsgiError, _ConfEnv](
            env.memory().try_clone(), _on_mem
        )
        guard case .some(conn) = env.asgi_connection() else:
            return Effect[NoneType, AsgiError, _ConfEnv].succeed[_on_mem](
                NoneType(), c.memory()
            )
        var scope = conn.scope()
        if scope.is_websocket():
            return asgi_receive[AsgiError, _ConfEnv](
                c, _id_err
            ).flat_map_with_storage[Int, NoneType, _ws_after_connect](c, 0)

        _ = (
            env.state_slot()
            ._unsafe_mut_pointer()[]
            .effect_http_hits.fetch_add(1)
        )
        if scope.path_equals("/many-headers"):
            # Exercise parameterized `HeaderBuf[32]` with 20 headers (> old 16 cap!).
            var hdrs = HeaderBuf[32]()
            _ = hdrs.push_static["content-type", "text/plain"]()
            _ = hdrs.push_static["x-h01", "v01"]()
            _ = hdrs.push_static["x-h02", "v02"]()
            _ = hdrs.push_static["x-h03", "v03"]()
            _ = hdrs.push_static["x-h04", "v04"]()
            _ = hdrs.push_static["x-h05", "v05"]()
            _ = hdrs.push_static["x-h06", "v06"]()
            _ = hdrs.push_static["x-h07", "v07"]()
            _ = hdrs.push_static["x-h08", "v08"]()
            _ = hdrs.push_static["x-h09", "v09"]()
            _ = hdrs.push_static["x-h10", "v10"]()
            _ = hdrs.push_static["x-h11", "v11"]()
            _ = hdrs.push_static["x-h12", "v12"]()
            _ = hdrs.push_static["x-h13", "v13"]()
            _ = hdrs.push_static["x-h14", "v14"]()
            _ = hdrs.push_static["x-h15", "v15"]()
            _ = hdrs.push_static["x-h16", "v16"]()
            _ = hdrs.push_static["x-h17", "v17"]()
            _ = hdrs.push_static["x-h18", "v18"]()
            _ = hdrs.push_static["x-h19", "v19"]()
            return asgi_send_http_complete[AsgiError, _ConfEnv, 32](
                c, _id_err, UInt16(200), hdrs, AsgiBytes.from_static("twenty")
            )
        return (
            HttpResponseHandle.begin(conn)
            .complete_static[404, "text/plain", AsgiError, _ConfEnv](
                c, _id_err, "miss"
            )
            .map_with_storage[Int, NoneType, _drop_http_done](c, 0)
        )
    except err:
        return Effect[NoneType, AsgiError, _ConfEnv].refused(err^, _on_mem)


def _connect_loopback(port: UInt16) -> c_int:
    var fd = external_call["socket", c_int](c_int(2), c_int(1), c_int(0))
    if fd < 0:
        return c_int(-1)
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
        return c_int(-1)
    return fd


def _raw_http_utf8(port: UInt16, raw_req: StaticString) -> String:
    var fd = _connect_loopback(port)
    if fd < 0:
        return String("")
    var req_bytes = raw_req.as_bytes()
    _ = external_call["send", c_size_t](
        fd, req_bytes.unsafe_ptr(), c_size_t(len(req_bytes)), c_int(0)
    )
    var raw_out = List[UInt8]()
    var buf = Array[UInt8, 512](fill=UInt8(0))
    while True:
        var n = external_call["recv", Int](
            fd, Pointer(to=buf[0]), c_size_t(512), c_int(0)
        )
        if n <= 0:
            break
        for i in range(n):
            raw_out.append(buf[i])
    _ = external_call["close", c_int](fd)
    if len(raw_out) == 0:
        return String("")
    var span = Span[UInt8, ImmUntrackedOrigin](
        unsafe_ptr=Pointer[UInt8, ImmUntrackedOrigin](
            unsafe_from_address=Int(raw_out.unsafe_ptr())
        ),
        length=len(raw_out),
    )
    var out = String(StringSpan(unsafe_from_utf8=span))
    _ = raw_out^
    return out^


def _probe_conformance_job(ctx: c_size_t) abi("C") -> Int32:
    var port = UInt16(Int(ctx))
    # 1. 1-FFI fast_sync route
    var r1 = _raw_http_utf8(
        port,
        "GET /fast HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n",
    )
    if "200 OK" not in r1 or "fast-1ffi" not in r1:
        print("FAIL r1:", r1)
        return Int32(1)

    # 2. Multi-byte UTF-8 percent-decoded path + full AsgiScope fields
    var r2 = _raw_http_utf8(
        port,
        (
            "GET /caf%C3%A9/%F0%9F%A6%80?k=v HTTP/1.1\r\nHost:"
            " localhost\r\nConnection: close\r\n\r\n"
        ),
    )
    if (
        "ver=3.0|spec=2.4|scheme=http|root=/app|path=/café/🦀|raw=/caf%C3%A9/%F0%9F%A6%80|q=k=v|chost=127.0.0.1|shost=127.0.0.1"
        not in r2
    ):
        print("FAIL r2:", r2)
        return Int32(2)

    # 3. Parameterized HeaderBuf[32] with 20 headers
    var r3 = _raw_http_utf8(
        port,
        (
            "GET /many-headers HTTP/1.1\r\nHost: localhost\r\nConnection:"
            " close\r\n\r\n"
        ),
    )
    if (
        "200 OK" not in r3
        or "x-h01: v01" not in r3
        or "x-h19: v19" not in r3
        or "twenty" not in r3
    ):
        print("FAIL r3:", r3)
        return Int32(3)

    # 4. WebSocket subprotocol negotiation + UTF-8 text + close frame with UTF-8 reason ("bye 🦀")
    var fd = _connect_loopback(port)
    if fd < 0:
        return Int32(4)
    var ws_req: StaticString = (
        "GET /ws HTTP/1.1\r\nHost: localhost\r\nConnection: Upgrade\r\n"
        "Upgrade: websocket\r\nSec-WebSocket-Version: 13\r\n"
        "Sec-WebSocket-Protocol: alpha, chat.v2\r\n"
        "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n"
    )
    var ws_req_b = ws_req.as_bytes()
    _ = external_call["send", c_size_t](
        fd, ws_req_b.unsafe_ptr(), c_size_t(len(ws_req_b)), c_int(0)
    )
    # Read 101 response headers
    var hdr_buf = Array[UInt8, 512](fill=UInt8(0))
    var n = external_call["recv", Int](
        fd, Pointer(to=hdr_buf[0]), c_size_t(512), c_int(0)
    )
    if n <= 0:
        _ = external_call["close", c_int](fd)
        return Int32(5)
    # Masked client text frame: "café 🦀" (10 UTF-8 bytes: 63 61 66 c3 a9 20 f0 9f a6 80), mask = 0,0,0,0
    var text_frame: Array[UInt8, 16] = [
        UInt8(0x81),
        UInt8(0x8A),
        UInt8(0x00),
        UInt8(0x00),
        UInt8(0x00),
        UInt8(0x00),
        UInt8(0x63),
        UInt8(0x61),
        UInt8(0x66),
        UInt8(0xC3),
        UInt8(0xA9),
        UInt8(0x20),
        UInt8(0xF0),
        UInt8(0x9F),
        UInt8(0xA6),
        UInt8(0x80),
    ]
    _ = external_call["send", c_size_t](
        fd, Pointer(to=text_frame[0]), c_size_t(16), c_int(0)
    )
    # Masked client close frame: code 1001 (0x03 0xE9) + "bye 🦀" (8 UTF-8 bytes: 62 79 65 20 f0 9f a6 80), total 10 bytes
    var close_frame: Array[UInt8, 16] = [
        UInt8(0x88),
        UInt8(0x8A),
        UInt8(0x00),
        UInt8(0x00),
        UInt8(0x00),
        UInt8(0x00),
        UInt8(0x03),
        UInt8(0xE9),
        UInt8(0x62),
        UInt8(0x79),
        UInt8(0x65),
        UInt8(0x20),
        UInt8(0xF0),
        UInt8(0x9F),
        UInt8(0xA6),
        UInt8(0x80),
    ]
    _ = external_call["send", c_size_t](
        fd, Pointer(to=close_frame[0]), c_size_t(16), c_int(0)
    )
    # Drain briefly until server observes close frame before closing TCP socket
    var drain_buf = Array[UInt8, 64](fill=UInt8(0))
    _ = external_call["recv", Int](
        fd, Pointer(to=drain_buf[0]), c_size_t(64), c_int(0)
    )
    _ = external_call["close", c_int](fd)
    return Int32(0)


def _use_conf_host(
    host: AsgiHost, c: EffectConstruction[AsgiError, _ConfEnv]
) -> Effect[Int32, AsgiError, _ConfEnv]:
    return asgi_tokio_blocking[AsgiError, _ConfEnv](
        c, _id_err, c_size_t(Int(host.port())), _probe_conformance_job
    )


def main() raises:
    var tokio_cfg = AsgiTokioConfig(
        worker_threads=UInt32(2),
        max_blocking_threads=UInt32(2),
        task_admission_limit=UInt32(256),
        blocking_admission_limit=UInt32(16),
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
    var state = (
        driver_mem.reserve[_ConfState]().initialize(_ConfState()).share()
    )
    var cancel = RunCancellation.prepare(driver_mem)

    var c = EffectConstruction[AsgiError, _ConfEnv](
        driver_mem.try_clone(), _on_mem
    )
    var app = (
        Effect[NoneType, AsgiError, _ConfEnv]
        .succeed[_on_mem](NoneType(), c.memory())
        .flat_map_with_storage[Int, NoneType, _conf_dispatch](c, 0)
    )
    var policy = AsgiPolicy[AsgiError, _ConfEnv](
        HostPolicy(UInt32(2000), True, True), _id_err, _on_err, None
    )
    var server = (
        AsgiServer[AsgiError, _ConfEnv]("127.0.0.1:0", cap, policy, app^)
        .with_root_path("/app")
        .with_fast_sync[_conf_fast_sync]()
    )
    var prog = server^.with_host[Int32, _use_conf_host, _on_mem](c)
    var services_slot = (
        driver_mem.reserve[_ConfServices]()
        .initialize(
            _ConfServices(
                driver_mem.try_clone(),
                cleanup_mem.try_clone(),
                rust_alloc^,
                payload_alloc^,
                rt^,
                state.try_clone(),
            )
        )
        .share()
    )
    var env = _ConfEnv(services_slot^, cancel^, None)
    var exit = run_effect_exit(prog^, env^)
    assert_true(exit.is_success())
    var probe_rc: Int32
    try:
        probe_rc = exit^.take()
    except reason:
        _ = reason^
        raise Error("expected success exit in test_asgi_conformance")
    assert_equal(probe_rc, Int32(0))

    # Verify exact 1-FFI fast_sync count (2 fast HTTP reqs, only 1 Effect HTTP req `/many-headers`)
    assert_equal(Int(state.value().fast_sync_hits.load()), 2)
    assert_equal(Int(state.value().effect_http_hits.load()), 1)
    assert_equal(Int(state.value().ws_subproto_ok.load()), 1)
    assert_equal(Int(state.value().ws_utf8_text_ok.load()), 1)
    assert_equal(Int(state.value().ws_close_code.load()), 1001)
    assert_equal(Int(state.value().ws_close_reason_ok.load()), 1)

    _ = state^
    assert_equal(rust_mem.usage().active, 0)
    assert_equal(driver_mem.usage().active, 0)
    assert_equal(payload_mem.usage().active, 0)
    assert_equal(cleanup_mem.usage().active, 0)
    _ = sealed^
    print("PASS: test_asgi_conformance")
