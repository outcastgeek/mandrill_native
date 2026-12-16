"""Interior-mutable runtime telemetry counters and bound ports backed by `effect.concurrent.AtomicRef`."""

from effect import AtomicRef, MemoryError, PreparedMemory
from effect.core.capture import UnsafeAuditedCapture


@fieldwise_init
struct CafeStatsSnapshot(
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    """Immutable snapshot of all runtime Cafe counters and bound TCP ports."""

    var started: Int64
    var stopped: Int64
    var requests_served: Int64
    var menu_cache_hits: Int64
    var menu_renders: Int64
    var pickup_orders_collected: Int64
    var ws_messages_handled: Int64
    var otel_spans_observed: Int64
    var auth_logins: Int64
    var http_port: Int
    var metrics_port: Int

    @staticmethod
    def audit_capture():
        pass

    @staticmethod
    def zeroed(http_port: Int = 0, metrics_port: Int = 0) -> Self:
        return Self(
            Int64(0),
            Int64(0),
            Int64(0),
            Int64(0),
            Int64(0),
            Int64(0),
            Int64(0),
            Int64(0),
            Int64(0),
            http_port,
            metrics_port,
        )


def _read_snapshot(st: CafeStatsSnapshot) -> CafeStatsSnapshot:
    return st


def _inc_started(mut st: CafeStatsSnapshot) -> NoneType:
    st.started += Int64(1)
    return None


def _inc_stopped(mut st: CafeStatsSnapshot) -> NoneType:
    st.stopped += Int64(1)
    return None


def _inc_requests(mut st: CafeStatsSnapshot) -> NoneType:
    st.requests_served += Int64(1)
    return None


def _inc_menu_cache_hits(mut st: CafeStatsSnapshot) -> NoneType:
    st.menu_cache_hits += Int64(1)
    return None


def _inc_menu_renders(mut st: CafeStatsSnapshot) -> NoneType:
    st.menu_renders += Int64(1)
    return None


def _inc_orders_collected(mut st: CafeStatsSnapshot) -> NoneType:
    st.pickup_orders_collected += Int64(1)
    return None


def _inc_ws_messages(mut st: CafeStatsSnapshot) -> Int64:
    st.ws_messages_handled += Int64(1)
    return st.ws_messages_handled


def _inc_otel_spans(mut st: CafeStatsSnapshot) -> NoneType:
    st.otel_spans_observed += Int64(1)
    return None


def _inc_auth_logins(mut st: CafeStatsSnapshot) -> NoneType:
    st.auth_logins += Int64(1)
    return None


struct CafeStats(Movable, UnsafeAuditedCapture):
    """Runtime telemetry counters and bound ports stored in `effect.concurrent.AtomicRef`.
    """

    var memory_mb: Int
    var otel_console: Bool
    var _counters: AtomicRef[CafeStatsSnapshot]

    @staticmethod
    def audit_capture():
        pass

    def __init__(
        out self,
        memory_mb: Int,
        otel_console: Bool,
        var counters: AtomicRef[CafeStatsSnapshot],
    ):
        self.memory_mb = memory_mb
        self.otel_console = otel_console
        self._counters = counters^

    @staticmethod
    def create(
        memory: PreparedMemory,
        memory_mb: Int,
        metrics_port: Int,
        http_port: Int,
        otel_console: Bool,
    ) raises MemoryError -> Self:
        var prepared = AtomicRef[CafeStatsSnapshot].prepare(
            memory, CafeStatsSnapshot.zeroed(http_port, metrics_port)
        )
        try:
            var cell = prepared^.take()
            return Self(memory_mb, otel_console, cell^)
        except refusal:
            raise refusal.reason.copy()

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.memory_mb,
            self.otel_console,
            self._counters.try_clone(),
        )

    def snapshot(self) -> CafeStatsSnapshot:
        return self._counters.with_now(_read_snapshot)

    def set_bound_ports(self, http_port: Int, metrics_port: Int):
        """Atomically record the OS-bound HTTP and Prometheus loopback ports."""

        def _set_ports(
            mut st: CafeStatsSnapshot,
        ) {http_port, metrics_port} -> NoneType:
            st.http_port = http_port
            st.metrics_port = metrics_port
            return None

        _ = self._counters.modify_in_place_now(_set_ports)

    def http_port(self) -> Int:
        return self.snapshot().http_port

    def metrics_port(self) -> Int:
        return self.snapshot().metrics_port

    def inc_started(self):
        _ = self._counters.modify_in_place_now(_inc_started)

    def inc_stopped(self):
        _ = self._counters.modify_in_place_now(_inc_stopped)

    def inc_requests(self):
        _ = self._counters.modify_in_place_now(_inc_requests)

    def inc_menu_cache_hits(self):
        _ = self._counters.modify_in_place_now(_inc_menu_cache_hits)

    def inc_menu_renders(self):
        _ = self._counters.modify_in_place_now(_inc_menu_renders)

    def inc_orders_collected(self):
        _ = self._counters.modify_in_place_now(_inc_orders_collected)

    def inc_ws_messages(self) -> Int64:
        return self._counters.modify_in_place_now(_inc_ws_messages)

    def inc_otel_spans(self):
        _ = self._counters.modify_in_place_now(_inc_otel_spans)

    def inc_auth_logins(self):
        _ = self._counters.modify_in_place_now(_inc_auth_logins)
