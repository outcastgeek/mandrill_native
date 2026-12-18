"""Hybrid runtime diagnostics built on `effect.ProviderAdmission`, `effect.concurrent.AtomicRef`,
`effect.concurrent.watch`, and POSIX `getrusage`.

Mirrors `crates/effect_server_web/src/diagnostics.rs`:
- `OperationTracker` & `OperationGuard`: active in-flight operation counting delegates directly to
  `effect.ProviderAdmission(AdmissionCapacity.unbounded())` + `PreparedAdmissionPermit`, while
  completion/latency counters live inside `effect.concurrent.AtomicRef` (zero raw `MutUnsafeUntrackedOrigin` casts).
- `RuntimeSampler`: latest-value snapshot publication & live subscriber notifications delegate directly to
  `effect.concurrent.watch.prepared_watch` (`WatchSender[DiagnosticsSnapshot]` + `AtomicRef[WatchReceiver[DiagnosticsSnapshot]]`),
  borrowing without cloning `WatchReceiver` on every `latest()` call and enabling reactive SSE subscriptions via `subscribe()`.
"""

from effect import (
    AdmissionCapacity,
    AdmissionError,
    AtomicRef,
    MemoryError,
    Outcome,
    PreparedAdmissionPermit,
    PreparedMemory,
    ProviderAdmission,
    WatchReceiver,
    WatchSender,
    prepared_watch,
)
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from .errors import WEB_ERR_NATIVE_IO, WebError
from .ffi import (
    CWebProcessDiagnostics,
    WEB_OK,
    ffi_web_diagnostics_process,
)
from .security import WebRuntimeHandle


@fieldwise_init
struct ProcessDiagnostics(
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    """Native POSIX `getrusage(RUSAGE_SELF)` process snapshot."""

    var user_cpu_micros: UInt64
    var system_cpu_micros: UInt64
    var peak_resident_bytes: UInt64
    var voluntary_ctx_switches: UInt64
    var involuntary_ctx_switches: UInt64
    var unix_timestamp_ms: UInt64
    var process_id: UInt32
    var cpu_available: Bool
    var rss_available: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    @staticmethod
    def from_c(raw: CWebProcessDiagnostics) -> Self:
        return Self(
            raw.user_cpu_micros,
            raw.system_cpu_micros,
            raw.peak_resident_bytes,
            raw.voluntary_ctx_switches,
            raw.involuntary_ctx_switches,
            raw.unix_timestamp_ms,
            raw.process_id,
            raw.cpu_available != UInt8(0),
            raw.rss_available != UInt8(0),
        )

    def total_cpu_micros(self) -> UInt64:
        return self.user_cpu_micros + self.system_cpu_micros


def process_diagnostics(
    web_runtime: WebRuntimeHandle,
) raises WebError -> ProcessDiagnostics:
    """Query live POSIX process CPU time, peak resident bytes, and context switches via regional `RunFrames`.
    """
    var raw = CWebProcessDiagnostics.zeroed()
    var st = ffi_web_diagnostics_process(web_runtime.raw_handle(), raw)
    if st != WEB_OK:
        raise WebError.from_status(st)
    return ProcessDiagnostics.from_c(raw)


@fieldwise_init
struct OperationStats(
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    var active_operations: Int
    var total_started: UInt64
    var total_completed: UInt64
    var total_failed: UInt64
    var total_latency_micros: UInt64
    var max_latency_micros: UInt64

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def mean_latency_micros(self) -> UInt64:
        var finished = self.total_completed + self.total_failed
        if finished == UInt64(0):
            return UInt64(0)
        return self.total_latency_micros // finished


@fieldwise_init
struct _OperationStatsCell(
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    """Cumulative completion and latency telemetry guarded by `effect.concurrent.AtomicRef`.
    """

    var started: UInt64
    var completed: UInt64
    var failed: UInt64
    var latency_sum_us: UInt64
    var latency_max_us: UInt64

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self):
        self.started = UInt64(0)
        self.completed = UInt64(0)
        self.failed = UInt64(0)
        self.latency_sum_us = UInt64(0)
        self.latency_max_us = UInt64(0)


def _record_completion(
    cell: AtomicRef[_OperationStatsCell],
    latency_micros: UInt64,
    succeeded: Bool,
):
    def apply(
        mut st: _OperationStatsCell,
    ) {latency_micros, succeeded} -> NoneType:
        if succeeded:
            st.completed += UInt64(1)
        else:
            st.failed += UInt64(1)
        st.latency_sum_us += latency_micros
        if latency_micros > st.latency_max_us:
            st.latency_max_us = latency_micros
        return None

    _ = cell.modify_in_place_now(apply)


def _increment_started(mut st: _OperationStatsCell) -> NoneType:
    st.started += UInt64(1)
    return None


def _snapshot_stats_cell(st: _OperationStatsCell) -> _OperationStatsCell:
    return st


def _tracker_err_from_memory(err: MemoryError) -> WebError:
    return WebError.memory(err)


def _tracker_err_from_admission(err: AdmissionError) -> WebError:
    if err.code == AdmissionError.Closed.code:
        return WebError.rejected(String("operation tracker closed"))
    if err.code == AdmissionError.Full.code:
        return WebError.rejected(String("operation tracker full"))
    return WebError.rejected(String("operation tracker refused"))


struct OperationGuard(Movable, UnsafeAuditedCapture):
    """Linear guard holding an `effect.PreparedAdmissionPermit` and recording latency on retirement.
    """

    var _permit: Optional[PreparedAdmissionPermit]
    var _cell: Optional[AtomicRef[_OperationStatsCell]]
    var _finished: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Optional[PreparedAdmissionPermit]]()

    def __init__(
        out self,
        var permit: PreparedAdmissionPermit,
        var cell: AtomicRef[_OperationStatsCell],
    ):
        self._permit = Optional(permit^)
        self._cell = Optional(cell^)
        self._finished = False

    def finish(mut self, latency_micros: UInt64, succeeded: Bool = True):
        """Record completion and retire the permit once, preventing `__deinit__` double-finish.
        """
        if self._finished:
            return
        self._finished = True
        if self._cell:
            var slot = self._cell.take()
            _record_completion(slot, latency_micros, succeeded)
            _ = slot^
        if self._permit:
            var p = self._permit.take()
            _ = p^

    def complete(deinit self, latency_micros: UInt64, succeeded: Bool = True):
        """Consume this guard, record completion latency (if not already finished), and retire the permit.
        """
        if not self._finished:
            if self._cell:
                var slot = self._cell.take()
                _record_completion(slot, latency_micros, succeeded)
                _ = slot^
        if self._permit:
            var p = self._permit.take()
            _ = p^

    def __deinit__(deinit self):
        if not self._finished:
            if self._cell:
                var slot = self._cell.take()
                _record_completion(slot, UInt64(0), False)
                _ = slot^
        if self._permit:
            var p = self._permit.take()
            _ = p^


struct OperationTracker(Movable, UnsafeAuditedCapture):
    """Active operation & latency tracker backed by `effect.ProviderAdmission(Unbounded)` + `AtomicRef`.
    """

    var _admission: ProviderAdmission
    var _cell: AtomicRef[_OperationStatsCell]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[ProviderAdmission]()

    def __init__(
        out self,
        var admission: ProviderAdmission,
        var cell: AtomicRef[_OperationStatsCell],
    ):
        self._admission = admission^
        self._cell = cell^

    @staticmethod
    def create(memory: PreparedMemory) raises WebError -> Self:
        var adm: ProviderAdmission
        try:
            # `OperationTracker` never exposes `stop()`/`drain()`, so 0 drain listeners are required.
            adm = ProviderAdmission.prepare(
                memory, AdmissionCapacity.unbounded(), 0
            )
        except mem_err:
            raise WebError.memory(mem_err)
        var prepared = AtomicRef[_OperationStatsCell].prepare(
            memory, _OperationStatsCell()
        )
        try:
            var cell = prepared^.take()
            return Self(adm^, cell^)
        except refusal:
            raise WebError.memory(refusal.reason)

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._admission.try_clone(), self._cell.try_clone())

    def begin(self) raises WebError -> OperationGuard:
        var permit: PreparedAdmissionPermit
        try:
            permit = self._admission.admit()
        except adm_err:
            raise adm_err.visit[WebError](
                _tracker_err_from_memory, _tracker_err_from_admission
            )
        var cloned_cell: AtomicRef[_OperationStatsCell]
        try:
            cloned_cell = self._cell.try_clone()
        except mem_err:
            raise WebError.memory(mem_err)
        _ = self._cell.modify_in_place_now(_increment_started)
        return OperationGuard(permit^, cloned_cell^)

    def current_active(self) -> Int:
        return self._admission.active()

    def stats(self) -> OperationStats:
        var snap = self._cell.with_now(_snapshot_stats_cell)
        return OperationStats(
            self._admission.active(),
            snap.started,
            snap.completed,
            snap.failed,
            snap.latency_sum_us,
            snap.latency_max_us,
        )


@fieldwise_init
struct DiagnosticsSnapshot(
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    """Combined safe process + operation runtime snapshot."""

    var version: UInt64
    var process: ProcessDiagnostics
    var operations: OperationStats
    var degraded: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass


def _borrow_watch_latest(
    mut rx: WatchReceiver[DiagnosticsSnapshot],
) -> Outcome[Optional[DiagnosticsSnapshot], MemoryError]:
    try:
        var view = rx.borrow_and_update()
        if case .some(v) = view:
            return Outcome[Optional[DiagnosticsSnapshot], MemoryError].success(
                Optional(v.value())
            )
        return Outcome[Optional[DiagnosticsSnapshot], MemoryError].success(None)
    except mem_err:
        return Outcome[Optional[DiagnosticsSnapshot], MemoryError].failure(
            mem_err^
        )


def _clone_watch_receiver(
    rx: WatchReceiver[DiagnosticsSnapshot],
) -> Outcome[WatchReceiver[DiagnosticsSnapshot], MemoryError]:
    try:
        return Outcome[WatchReceiver[DiagnosticsSnapshot], MemoryError].success(
            rx.try_clone()
        )
    except mem_err:
        return Outcome[WatchReceiver[DiagnosticsSnapshot], MemoryError].failure(
            mem_err^
        )


struct RuntimeSampler(Movable, UnsafeAuditedCapture):
    """Latest-value runtime sampler backed by `effect.concurrent.watch` (`WatchSender` + `AtomicRef[WatchReceiver]`).
    """

    var _web_runtime: WebRuntimeHandle
    var _sender: WatchSender[DiagnosticsSnapshot]
    var _receiver: AtomicRef[WatchReceiver[DiagnosticsSnapshot]]
    var _tracker: OperationTracker
    var _interval_ms: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[WebRuntimeHandle]()
        require_owned_capture[WatchSender[DiagnosticsSnapshot]]()
        require_owned_capture[OperationTracker]()

    def __init__(
        out self,
        var web_runtime: WebRuntimeHandle,
        var sender: WatchSender[DiagnosticsSnapshot],
        var receiver: AtomicRef[WatchReceiver[DiagnosticsSnapshot]],
        var tracker: OperationTracker,
        interval_ms: Int,
    ):
        self._web_runtime = web_runtime^
        self._sender = sender^
        self._receiver = receiver^
        self._tracker = tracker^
        self._interval_ms = interval_ms

    @staticmethod
    def create(
        web_runtime: WebRuntimeHandle,
        memory: PreparedMemory,
        tracker: OperationTracker,
        interval_ms: Int,
    ) raises WebError -> Self:
        if interval_ms <= 0:
            raise WebError.configuration(
                String("RuntimeSampler interval_ms must be > 0")
            )
        var proc = process_diagnostics(web_runtime)
        var initial = DiagnosticsSnapshot(
            UInt64(1), proc, tracker.stats(), False
        )
        var outcome = prepared_watch(memory, memory, memory, initial)
        var pair: Tuple[
            WatchSender[DiagnosticsSnapshot],
            WatchReceiver[DiagnosticsSnapshot],
        ]
        try:
            pair = outcome^.take()
        except refusal:
            raise WebError.memory(refusal.reason)
        var sender, receiver = pair^
        var rx_outcome = AtomicRef[WatchReceiver[DiagnosticsSnapshot]].prepare(
            memory, receiver^
        )
        var rx_ref: AtomicRef[WatchReceiver[DiagnosticsSnapshot]]
        try:
            rx_ref = rx_outcome^.take()
        except refusal:
            raise WebError.memory(refusal.reason)
        try:
            var cloned_rt = web_runtime.try_clone()
            var cloned_tracker = tracker.try_clone()
            return Self(
                cloned_rt^, sender^, rx_ref^, cloned_tracker^, interval_ms
            )
        except mem_err:
            raise WebError.memory(mem_err)

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self._web_runtime.try_clone(),
            self._sender.try_clone(),
            self._receiver.try_clone(),
            self._tracker.try_clone(),
            self._interval_ms,
        )

    def subscribe(
        self,
    ) raises MemoryError -> WatchReceiver[DiagnosticsSnapshot]:
        """Create an independent `effect.WatchReceiver` cursor for live SSE telemetry streams.
        """
        var cloned = self._receiver.with_now(_clone_watch_receiver)
        return cloned^.take()

    def interval_ms(self) -> Int:
        return self._interval_ms

    def latest(self) raises WebError -> DiagnosticsSnapshot:
        """Borrow the latest published immutable `DiagnosticsSnapshot` without cloning `WatchReceiver`.
        """
        var outcome = self._receiver.modify_in_place_now(_borrow_watch_latest)
        var snap_opt: Optional[DiagnosticsSnapshot]
        try:
            snap_opt = outcome^.take()
        except mem_err:
            raise WebError.memory(mem_err)
        if case .some(snap) = snap_opt:
            return snap
        raise WebError.defect(
            String("RuntimeSampler watch has no published snapshot")
        )

    def sample_now(self) raises WebError -> DiagnosticsSnapshot:
        """Refresh latest snapshot via `WatchSender.publish_retained`, waking all parked subscribers.
        """
        var prev = self.latest()
        var ops = self._tracker.stats()
        var proc_opt: Optional[ProcessDiagnostics]
        try:
            proc_opt = process_diagnostics(self._web_runtime)
        except proc_err:
            if proc_err.kind == WEB_ERR_NATIVE_IO:
                proc_opt = None
            else:
                raise proc_err^
        var next_ver = prev.version + UInt64(1)
        var next_snap: DiagnosticsSnapshot
        if case .some(proc) = proc_opt:
            next_snap = DiagnosticsSnapshot(next_ver, proc, ops, False)
        else:
            next_snap = DiagnosticsSnapshot(next_ver, prev.process, ops, True)
        var published = self._sender.publish_retained(next_snap)
        try:
            _ = published^.take()
        except refusal:
            raise WebError.memory(refusal.reason)
        return next_snap
