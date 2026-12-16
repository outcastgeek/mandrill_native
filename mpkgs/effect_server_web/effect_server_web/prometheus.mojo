"""Isolated loopback Prometheus `/metrics` host backed strictly by consumer's `Region[WebSegment]`.

Wraps untouched `crates/effect_server_web::management::with_prepared_prometheus_host` via
`effect_server_web_bridge`. Rejects non-loopback addresses, uses a private caller-owned
`prometheus::Registry` (zero global registry), and guarantees `0` leaked bytes on teardown.
"""

from std.collections.string import StringSpan
from std.ffi import c_size_t
from effect import MemoryError, PreparedMemory, SharedSlot
from effect.core.capture import UnsafeAuditedCapture
from effect_sql import SharedTokioRuntime
from .demand import WebCapacities
from .errors import WebError
from .ffi import (
    CWebBoundAddr,
    CWebPrometheusConfig,
    CWebSlice,
    WEB_OK,
    assert_web_c_abi_layouts,
    ffi_web_prometheus_destroy,
    ffi_web_prometheus_inc_counter,
    ffi_web_prometheus_observe_histogram,
    ffi_web_prometheus_set_gauge,
    ffi_web_prometheus_start,
    ffi_web_prometheus_stop,
)
from .security import WebRuntimeHandle


struct PrometheusHostConfig(Copyable, Movable, UnsafeAuditedCapture):
    """Caller-supplied loopback bind address, scrape path, and explicit bounded capacities (zero defaults).
    """

    var bind_addr: String
    var scrape_path: String
    var max_scrapes: Int
    var max_output_bytes: Int
    var collector_capacity: Int
    var max_metric_name_bytes: Int
    var body_frames: Int
    var body_chunk_bytes: Int
    var host_drain_timeout_ms: UInt64
    var panic_message_bytes: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        var bind_addr: String,
        var scrape_path: String,
        max_scrapes: Int,
        max_output_bytes: Int,
        collector_capacity: Int,
        max_metric_name_bytes: Int,
        body_frames: Int,
        body_chunk_bytes: Int,
        host_drain_timeout_ms: UInt64,
        panic_message_bytes: Int,
    ):
        self.bind_addr = bind_addr^
        self.scrape_path = scrape_path^
        self.max_scrapes = max_scrapes
        self.max_output_bytes = max_output_bytes
        self.collector_capacity = collector_capacity
        self.max_metric_name_bytes = max_metric_name_bytes
        self.body_frames = body_frames
        self.body_chunk_bytes = body_chunk_bytes
        self.host_drain_timeout_ms = host_drain_timeout_ms
        self.panic_message_bytes = panic_message_bytes

    def __init__(out self, *, copy: Self):
        self.bind_addr = copy.bind_addr.copy()
        self.scrape_path = copy.scrape_path.copy()
        self.max_scrapes = copy.max_scrapes
        self.max_output_bytes = copy.max_output_bytes
        self.collector_capacity = copy.collector_capacity
        self.max_metric_name_bytes = copy.max_metric_name_bytes
        self.body_frames = copy.body_frames
        self.body_chunk_bytes = copy.body_chunk_bytes
        self.host_drain_timeout_ms = copy.host_drain_timeout_ms
        self.panic_message_bytes = copy.panic_message_bytes

    @staticmethod
    def from_capacities(
        var bind_addr: String,
        var scrape_path: String,
        capacities: WebCapacities,
    ) raises WebError -> Self:
        """Project consumer-supplied `WebCapacities` directly into `PrometheusHostConfig` (zero defaults).
        """
        if not capacities.prometheus_enabled:
            raise WebError.configuration(
                String(
                    "PrometheusHostConfig.from_capacities requires"
                    " capacities.prometheus_enabled == True"
                )
            )
        var cfg = Self(
            bind_addr^,
            scrape_path^,
            Int(capacities.prometheus_max_scrapes),
            Int(capacities.prometheus_output_bytes),
            Int(capacities.prometheus_collector_capacity),
            Int(capacities.prometheus_metric_name_bytes),
            Int(capacities.prometheus_body_frames),
            Int(capacities.prometheus_body_chunk_bytes),
            UInt64(capacities.prometheus_host_drain_timeout_ms),
            Int(capacities.prometheus_panic_message_bytes),
        )
        cfg.validate()
        return cfg^

    def validate(self) raises WebError:
        if (
            self.max_scrapes <= 0
            or self.max_output_bytes <= 0
            or self.collector_capacity <= 0
            or self.max_metric_name_bytes <= 0
            or self.body_frames <= 0
            or self.body_chunk_bytes <= 0
            or self.host_drain_timeout_ms == UInt64(0)
            or self.panic_message_bytes <= 0
        ):
            raise WebError.configuration(
                String(
                    "PrometheusHostConfig requires strictly positive scrapes,"
                    " output bytes, collector capacity, metric name bytes, body"
                    " frames, body chunk bytes, drain timeout, and panic"
                    " message bytes"
                )
            )


struct _PrometheusHostOwner(Movable, UnsafeAuditedCapture):
    var handle: c_size_t

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, handle: c_size_t):
        self.handle = handle

    def __deinit__(deinit self):
        if self.handle != c_size_t(0):
            ffi_web_prometheus_destroy(self.handle)


struct PrometheusHost(Movable, UnsafeAuditedCapture):
    """Live isolated loopback `/metrics` host with counter, gauge, and histogram recording.
    """

    var _owner: SharedSlot[_PrometheusHostOwner]
    var _bound: CWebBoundAddr

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        var owner: SharedSlot[_PrometheusHostOwner],
        var bound: CWebBoundAddr,
    ):
        self._owner = owner^
        self._bound = bound^

    @staticmethod
    def start(
        web_runtime: WebRuntimeHandle,
        tokio_runtime: SharedTokioRuntime,
        control_memory: PreparedMemory,
        config: PrometheusHostConfig,
    ) raises WebError -> Self:
        """Start the isolated loopback Prometheus host inside `web_runtime`'s `Region[WebSegment]`.
        """
        assert_web_c_abi_layouts()
        config.validate()
        var c_cfg = CWebPrometheusConfig(
            CWebSlice.from_span(config.bind_addr.as_bytes()),
            CWebSlice.from_span(config.scrape_path.as_bytes()),
            c_size_t(config.max_scrapes),
            c_size_t(config.max_output_bytes),
            c_size_t(config.collector_capacity),
            c_size_t(config.max_metric_name_bytes),
            c_size_t(config.body_frames),
            c_size_t(config.body_chunk_bytes),
            config.host_drain_timeout_ms,
            c_size_t(config.panic_message_bytes),
        )
        var bound = CWebBoundAddr.zeroed()
        var status = Int32(0)
        var raw = ffi_web_prometheus_start(
            web_runtime.raw_handle(),
            tokio_runtime.raw_handle(),
            c_cfg,
            bound,
            status,
        )
        if status != WEB_OK or raw == c_size_t(0):
            raise WebError.from_status(status)
        try:
            var slot = (
                control_memory.reserve[_PrometheusHostOwner]()
                .initialize(_PrometheusHostOwner(raw))
                .share()
            )
            return Self(slot^, bound^)
        except mem_err:
            ffi_web_prometheus_destroy(raw)
            raise WebError.memory(mem_err)

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._owner.try_clone(), self._bound.copy())

    def port(self) -> Int:
        return Int(self._bound.port)

    def is_ipv6(self) -> Bool:
        return self._bound.is_ipv6 != UInt8(0)

    def host_string(self) -> String:
        if self.is_ipv6():
            return String("::1")
        return (
            String(Int(self._bound.ip_bytes[0]))
            + "."
            + String(Int(self._bound.ip_bytes[1]))
            + "."
            + String(Int(self._bound.ip_bytes[2]))
            + "."
            + String(Int(self._bound.ip_bytes[3]))
        )

    def inc_counter(
        self, name: StringSpan, help: StringSpan, delta: UInt64
    ) raises WebError:
        var st = ffi_web_prometheus_inc_counter(
            self._owner.value().handle,
            CWebSlice.from_span(name.as_bytes()),
            CWebSlice.from_span(help.as_bytes()),
            delta,
        )
        if st != WEB_OK:
            raise WebError.from_status(st)

    def set_gauge(
        self, name: StringSpan, help: StringSpan, value: Float64
    ) raises WebError:
        var st = ffi_web_prometheus_set_gauge(
            self._owner.value().handle,
            CWebSlice.from_span(name.as_bytes()),
            CWebSlice.from_span(help.as_bytes()),
            value,
        )
        if st != WEB_OK:
            raise WebError.from_status(st)

    def observe_histogram(
        self, name: StringSpan, help: StringSpan, value: Float64
    ) raises WebError:
        var st = ffi_web_prometheus_observe_histogram(
            self._owner.value().handle,
            CWebSlice.from_span(name.as_bytes()),
            CWebSlice.from_span(help.as_bytes()),
            value,
        )
        if st != WEB_OK:
            raise WebError.from_status(st)

    def stop(self):
        """Gracefully drain and stop the loopback Prometheus host (idempotent).
        """
        ffi_web_prometheus_stop(self._owner.value().handle)
