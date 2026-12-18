"""100% pure-Mojo admission controls built directly on `mpkgs/effect` core engines (0 FFI hops).

Mirrors `crates/effect_server_web/src/admission.rs`:
- `Maintenance`: shared `effect.concurrent.AtomicRef[UInt8]` (`MAINT_OPEN | MAINT_READ_ONLY | MAINT_DRAINING`)
  with explicit `RetryAfter` (zero raw `MutUnsafeUntrackedOrigin` pointer casts).
- `SessionAdmission` & linear `SessionPermit`: delegates directly to `effect.ProviderAdmission` +
  `effect.PreparedAdmissionPermit` (uses `stop_now()`, `stop()`, and `PreparedAdmissionError.visit(...)`).
- `finite`: positive-deadline `Effect` timeout wrapper delegating directly to `effect.timeout`.
- `RateLimiter` & `enforce_rate`: delegates directly to `effect.persistence.MemoryRateLimitStore`,
  `effect.persistence.RateLimiter`, `effect.persistence.RateLimitPolicy`,
  `effect.data.primary_key.StableKey`, `effect.time.duration.UtcMillis`, and `env.clock().now().as_milliseconds()`.
"""

from std.collections.string import StringSpan
from effect import (
    AdmissionCapacity,
    AdmissionError,
    AtomicRef,
    Defect,
    Duration,
    Effect,
    EffectConstruction,
    Exit,
    FailureReason,
    Finalization,
    HasClock,
    HasMemory,
    KeyDomain,
    KeyNamespace,
    MemoryError,
    PreparedAdmissionPermit,
    PreparedMemory,
    ProviderAdmission,
    ProviderDrain,
    ProviderFailure,
    Refusal,
    StableKey,
    UtcMillis,
    timeout,
)
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from effect.persistence import (
    HasRateLimitStore,
    MemoryRateLimitError,
    MemoryRateLimitStore,
    PositiveRate,
    RateLimitError,
    RateLimitPeriod,
    RateLimitPolicy,
    RateLimitStoreCapacity,
    RateLimiter as CoreRateLimiter,
)
from effect.persistence.rate_limit.policy import (
    RateLimitDecision as CoreRateLimitDecision,
)
from effect.time.clock_wait import HasPreparedClock
from effect.time.scheduled import ScheduledEnvironment
from .errors import WebError

# Maintenance modes (exact match to crates/effect_server_web::admission::MaintenanceMode)
comptime MAINT_OPEN = UInt8(0)
comptime MAINT_READ_ONLY = UInt8(1)
comptime MAINT_DRAINING = UInt8(2)

# Operation admission classes (exact match to AdmissionClass)
comptime ADMISSION_READ = UInt8(0)
comptime ADMISSION_MUTATION = UInt8(1)
comptime ADMISSION_NEW_SESSION = UInt8(2)
comptime ADMISSION_OPERATIONAL = UInt8(3)


@fieldwise_init
struct RetryAfter(
    Copyable, Equatable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    """Explicit positive whole-second HTTP `Retry-After` guidance."""

    var seconds: UInt64

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    @staticmethod
    def from_seconds(seconds: UInt64) raises WebError -> Self:
        if seconds == UInt64(0):
            raise WebError.configuration(
                String("RetryAfter seconds must be > 0")
            )
        return Self(seconds)

    def header_value(self) -> String:
        return String(self.seconds)

    def __eq__(self, other: Self) -> Bool:
        return self.seconds == other.seconds


@fieldwise_init
struct MaintenanceRejection(
    Copyable, Equatable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    """Typed local rejection decision produced by `Maintenance`."""

    var mode: UInt8
    var admission_class: UInt8
    var retry_after: RetryAfter

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def is_write_hold(self) -> Bool:
        return self.mode == MAINT_READ_ONLY

    def __eq__(self, other: Self) -> Bool:
        return (
            self.mode == other.mode
            and self.admission_class == other.admission_class
            and self.retry_after == other.retry_after
        )


def _read_mode_byte(value: UInt8) -> UInt8:
    return value


struct Maintenance(Movable, UnsafeAuditedCapture):
    """Shared maintenance switch (`Open | ReadOnly | Draining`) backed by `effect.concurrent.AtomicRef[UInt8]`.
    """

    var _mode: AtomicRef[UInt8]
    var _retry_after: RetryAfter

    @staticmethod
    @inline(.always)
    def audit_capture():
        # Owns only an admitted `AtomicRef[UInt8]` (backed by `SharedSlot`) and trivial `RetryAfter`.
        pass

    def __init__(out self, var mode: AtomicRef[UInt8], retry_after: RetryAfter):
        self._mode = mode^
        self._retry_after = retry_after

    @staticmethod
    def create(
        memory: PreparedMemory,
        initial_mode: UInt8,
        retry_after: RetryAfter,
    ) raises WebError -> Self:
        if initial_mode > MAINT_DRAINING:
            raise WebError.configuration(String("invalid maintenance mode"))
        var prepared = AtomicRef[UInt8].prepare(memory, initial_mode)
        try:
            var cell = prepared^.take()
            return Self(cell^, retry_after)
        except refusal:
            raise WebError.memory(refusal.reason)

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._mode.try_clone(), self._retry_after)

    def mode(self) -> UInt8:
        return self._mode.with_now(_read_mode_byte)

    def set_mode(self, next_mode: UInt8) raises WebError:
        if next_mode > MAINT_DRAINING:
            raise WebError.configuration(String("invalid maintenance mode"))
        _ = self._mode.replace_now(next_mode)

    def retry_after(self) -> RetryAfter:
        return self._retry_after

    def traffic_ready(self) -> Bool:
        return self.mode() != MAINT_DRAINING

    def decision(
        self, admission_class: UInt8
    ) -> Optional[MaintenanceRejection]:
        """Return `None` if admitted, or `Some(MaintenanceRejection)` if excluded.
        """
        var current = self.mode()
        if (
            admission_class == ADMISSION_OPERATIONAL
            or current == MAINT_OPEN
            or (
                current == MAINT_READ_ONLY and admission_class == ADMISSION_READ
            )
        ):
            return None
        return MaintenanceRejection(
            current, admission_class, self.retry_after()
        )


struct _MaintSetCap(Movable, UnsafeAuditedCapture):
    var maint: Maintenance
    var next_mode: UInt8

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, var maint: Maintenance, next_mode: UInt8):
        self.maint = maint^
        self.next_mode = next_mode


def _exec_maint_set[
    R: HasMemory & Deinitable
](cap: _MaintSetCap, mut env: R) -> Exit[NoneType, WebError]:
    _ = env
    try:
        cap.maint.set_mode(cap.next_mode)
        return Exit[NoneType, WebError].success(None)
    except err:
        return Exit[NoneType, WebError].failure(
            FailureReason[WebError].expected(err^)
        )


def maintenance_set_effect[
    R: HasMemory & Deinitable
](
    construction: EffectConstruction[WebError, R],
    maint: Maintenance,
    next_mode: UInt8,
) raises WebError -> Effect[NoneType, WebError, R]:
    """Lazily publish a new maintenance mode under `Effect[NoneType, WebError, R]`.
    """
    try:
        var cloned = maint.try_clone()
        return Effect[NoneType, WebError, R].leaf_reason_with_storage[
            _MaintSetCap, _exec_maint_set[R]
        ](construction, _MaintSetCap(cloned^, next_mode))
    except mem_err:
        raise WebError.memory(mem_err)


struct _MaintAdmitCap[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory & Deinitable
](Movable, UnsafeAuditedCapture):
    var maint: Maintenance
    var admission_class: UInt8
    var admitted: Effect[Self.A, Self.E, Self.R]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()
        require_owned_capture[Self.R]()

    def __init__(
        out self,
        var maint: Maintenance,
        admission_class: UInt8,
        var admitted: Effect[Self.A, Self.E, Self.R],
    ):
        self.maint = maint^
        self.admission_class = admission_class
        self.admitted = admitted^

    def into_parts(
        deinit self,
    ) -> Tuple[Maintenance, UInt8, Effect[Self.A, Self.E, Self.R]]:
        return self.maint^, self.admission_class, self.admitted^


def _exec_maint_admit[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    on_rejected: def(MaintenanceRejection) thin -> E,
    on_memory: def(MemoryError) thin -> E,
](var cap: _MaintAdmitCap[A, E, R], var unused: NoneType, mut env: R) -> Effect[
    A, E, R
]:
    _ = unused
    var maint, admission_class, admitted = cap^.into_parts()
    if case .some(rej) = maint.decision(admission_class):
        _ = admitted^
        var mem: PreparedMemory
        try:
            mem = env.memory().try_clone()
        except mem_err:
            return Effect[A, E, R].refused(mem_err^, on_memory)
        return Effect[A, E, R].fail_once[on_memory](on_rejected(rej), mem)
    return admitted^


def maintenance_admit_effect[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    on_rejected: def(MaintenanceRejection) thin -> E,
    on_memory: def(MemoryError) thin -> E,
](
    construction: EffectConstruction[E, R],
    maint: Maintenance,
    admission_class: UInt8,
    var admitted: Effect[A, E, R],
) raises MemoryError -> Effect[A, E, R]:
    """Gate `admitted` through `maint` inside `Effect[A, E, R]` (atomic once-consumed capture).
    """
    var cloned = maint.try_clone()
    var mem = construction.memory().try_clone()
    var unit_eff = Effect[NoneType, E, R].succeed[on_memory](NoneType(), mem)
    return unit_eff^.flat_map_once_with_storage[
        _MaintAdmitCap[A, E, R],
        A,
        _exec_maint_admit[A, E, R, on_rejected, on_memory],
    ](
        construction,
        _MaintAdmitCap[A, E, R](cloned^, admission_class, admitted^),
    )


# ---------------------------------------------------------------------------
# Bounded Concurrent `SessionAdmission` + Linear `SessionPermit`
# Backed directly by `effect.ProviderAdmission` (no second semaphore!)
# ---------------------------------------------------------------------------


def _session_err_from_memory(err: MemoryError) -> WebError:
    return WebError.memory(err)


def _session_err_from_admission(err: AdmissionError) -> WebError:
    if err.code == AdmissionError.Closed.code:
        return WebError.rejected(String("session admission closed"))
    if err.code == AdmissionError.Full.code:
        return WebError.rejected(String("session admission full"))
    return WebError.rejected(String("session admission refused"))


struct SessionPermit(Movable, UnsafeAuditedCapture):
    """Linear (move-only, non-Copyable) session permit wrapping `effect.PreparedAdmissionPermit`.
    """

    var _permit: Optional[PreparedAdmissionPermit]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Optional[PreparedAdmissionPermit]]()

    def __init__(out self, var permit: PreparedAdmissionPermit):
        self._permit = Optional(permit^)

    def release(deinit self):
        """Explicitly release this permit early, retiring both capacity and driver counts.
        """
        if self._permit:
            var p = self._permit.take()
            _ = p^


struct SessionAdmission(Movable, UnsafeAuditedCapture):
    """Bounded concurrent session admission backed directly by `effect.ProviderAdmission`.
    """

    var _admission: ProviderAdmission
    var _maximum: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[ProviderAdmission]()

    def __init__(out self, var admission: ProviderAdmission, maximum: Int):
        self._admission = admission^
        self._maximum = maximum

    @staticmethod
    def create(
        memory: PreparedMemory, maximum: Int, listeners: Int
    ) raises WebError -> Self:
        if maximum <= 0:
            raise WebError.configuration(
                String("SessionAdmission maximum must be > 0")
            )
        if listeners < 0:
            raise WebError.configuration(
                String("SessionAdmission listeners cannot be negative")
            )
        try:
            var adm = ProviderAdmission.prepare(
                memory, AdmissionCapacity.bounded(maximum), listeners
            )
            return Self(adm^, maximum)
        except mem_err:
            raise WebError.memory(mem_err)

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._admission.try_clone(), self._maximum)

    def capacity(self) -> Int:
        return self._maximum

    def active(self) -> Int:
        return self._admission.active()

    def is_closed(self) -> Bool:
        return not self._admission.is_open()

    def close(self):
        """Close new session admission immediately, waking any drain listeners when idle.
        """
        self._admission.stop_now()

    def stop(self) raises MemoryError -> ProviderDrain:
        """Close admission and return `effect.ProviderDrain` to await active permit retirement.
        """
        return self._admission.stop()

    def try_acquire(self) raises WebError -> SessionPermit:
        """Reserve one `effect.PreparedAdmissionPermit` or fail with `WebError.rejected(...)`.
        """
        try:
            var permit = self._admission.admit()
            return SessionPermit(permit^)
        except err:
            raise err.visit[WebError](
                _session_err_from_memory, _session_err_from_admission
            )


# ---------------------------------------------------------------------------
# `finite`: Positive-Deadline `Effect` Timeout Wrapper
# ---------------------------------------------------------------------------


def finite[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: ScheduledEnvironment & HasPreparedClock,
    on_timeout: def() thin -> E,
    on_memory: def(MemoryError) thin -> E,
](
    var program: Effect[A, E, R],
    deadline: Duration,
    mut memory: PreparedMemory,
) raises WebError -> Effect[A, E, R]:
    """Apply a strictly positive deadline to `program` via `effect.timeout`."""
    if deadline.seconds() == UInt64(
        0
    ) and deadline.subsec_nanoseconds() == UInt32(0):
        raise WebError.configuration(String("finite deadline must be > 0"))
    try:
        return timeout[A, E, R, on_timeout, on_memory](
            program^, deadline, memory
        )
    except mem_err:
        raise WebError.memory(mem_err)


# ---------------------------------------------------------------------------
# Pure Mojo Rate Limiting Backed Directly by `effect.persistence.MemoryRateLimitStore`
# + `effect.persistence.RateLimiter` + `effect.data.primary_key.StableKey` + `UtcMillis`
# ---------------------------------------------------------------------------


struct _WebRateLimitDomain(KeyDomain):
    comptime TAG = String("effect_server_web.rate_limit")


def _rl_err_from_expected(err: MemoryRateLimitError) -> WebError:
    if err.code == MemoryRateLimitError.CapacityExceeded:
        return WebError.rejected(
            String("rate-limit store bucket capacity exceeded")
        )
    if err.code == MemoryRateLimitError.PolicyConflict:
        return WebError.configuration(
            String("rate-limit policy conflict for existing key")
        )
    if err.code == MemoryRateLimitError.ClockRegression:
        return WebError.configuration(
            String("rate-limit clock regression detected")
        )
    if err.code == MemoryRateLimitError.ArithmeticOverflow:
        return WebError.defect(String("rate-limit arithmetic overflow"))
    return WebError.defect(
        String("unexpected rate-limit store error code ") + String(err.code)
    )


def _rl_err_from_refusal(r: Refusal) -> WebError:
    return WebError.memory_code_error(
        r.code, String("rate-limit store memory refused")
    )


def _rl_err_from_interrupted() -> WebError:
    return WebError.rejected(String("rate-limit acquire interrupted"))


def _rl_err_from_provider(p: ProviderFailure) -> WebError:
    _ = p
    return WebError.rejected(String("rate-limit provider failure"))


def _rl_err_from_defect(d: Defect) -> WebError:
    _ = d
    return WebError.defect(String("rate-limit store defect"))


def _rl_err_from_finalized(f: Finalization[MemoryRateLimitError]) -> WebError:
    _ = f
    return WebError.defect(String("rate-limit store finalization error"))


@fieldwise_init
struct RateLimitDecision(
    Copyable, Equatable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    var allowed: Bool
    var remaining_tokens: Int
    var retry_after_ms: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    @staticmethod
    def from_core(decision: CoreRateLimitDecision) -> Self:
        if decision.is_allowed():
            var rem = decision.remaining()
            if case .some(r) = rem:
                return Self(True, Int(r), 0)
            return Self(True, 0, 0)
        if decision.is_denied():
            var rem = decision.remaining()
            var rem_val = 0
            if case .some(r) = rem:
                rem_val = Int(r)
            var wait_ms = 0
            if case .some(wait_dur) = decision.retry_after():
                var subsec_ns = UInt64(wait_dur.subsec_nanoseconds())
                var ceil_subsec_ms = (subsec_ns + UInt64(999_999)) // UInt64(
                    1_000_000
                )
                wait_ms = Int(
                    wait_dur.seconds() * UInt64(1000) + ceil_subsec_ms
                )
            return Self(False, rem_val, wait_ms)
        # `impossible_cost` / `adaptation_required`: non-retryable denial (retry_after_ms == 0).
        return Self(False, 0, 0)

    def __eq__(self, other: Self) -> Bool:
        return (
            self.allowed == other.allowed
            and self.remaining_tokens == other.remaining_tokens
            and self.retry_after_ms == other.retry_after_ms
        )


struct RateLimiter(Movable, UnsafeAuditedCapture):
    """Bounded rate limiter backed directly by `effect.persistence.MemoryRateLimitStore`,
    `effect.persistence.RateLimiter`, and `effect.data.primary_key.StableKey`.

    Supports fixed-window, token-bucket, and adaptive-window policies inside consumer `PreparedMemory`
    (zero global heap bucket lists or `String` keys).
    """

    var _store: MemoryRateLimitStore
    var _core: CoreRateLimiter[_WebRateLimitDomain]
    var _namespace: KeyNamespace[_WebRateLimitDomain]
    var _memory: PreparedMemory

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[MemoryRateLimitStore]()
        require_owned_capture[KeyNamespace[_WebRateLimitDomain]]()
        require_owned_capture[PreparedMemory]()

    def __init__(
        out self,
        var store: MemoryRateLimitStore,
        policy: RateLimitPolicy,
        var namespace: KeyNamespace[_WebRateLimitDomain],
        var memory: PreparedMemory,
    ):
        self._store = store^
        self._core = CoreRateLimiter[_WebRateLimitDomain].new(policy)
        self._namespace = namespace^
        self._memory = memory^

    @staticmethod
    def create_with_policy(
        memory: PreparedMemory,
        max_buckets: Int,
        policy: RateLimitPolicy,
        namespace: StringSpan,
    ) raises WebError -> Self:
        """Construct a rate limiter with any `effect.persistence.RateLimitPolicy` (fixed/token/adaptive).
        """
        if max_buckets <= 0:
            raise WebError.configuration(
                String("RateLimiter requires positive max_buckets")
            )
        var cap: RateLimitStoreCapacity
        try:
            cap = RateLimitStoreCapacity.bounded(UInt(max_buckets))
        except def_err:
            _ = def_err
            raise WebError.configuration(String("invalid rate-limit capacity"))
        var ns: KeyNamespace[_WebRateLimitDomain]
        try:
            ns = KeyNamespace[_WebRateLimitDomain](namespace, memory)
        except kerr:
            if case .some(mem_err) = kerr.memory:
                raise WebError.memory(mem_err)
            raise WebError.configuration(String("invalid rate-limit namespace"))
        try:
            var store = MemoryRateLimitStore.new(cap, memory)
            return Self(store^, policy, ns^, memory.try_clone())
        except mem_err:
            raise WebError.memory(mem_err)

    @staticmethod
    def create(
        memory: PreparedMemory,
        max_buckets: Int,
        capacity: Int,
        window_ms: Int64,
        namespace: StringSpan,
    ) raises WebError -> Self:
        """Create a bounded fixed-window rate limiter backed by `effect.persistence.MemoryRateLimitStore`.
        """
        if max_buckets <= 0 or capacity <= 0 or window_ms <= Int64(0):
            raise WebError.configuration(
                String(
                    "RateLimiter requires positive max_buckets, capacity, and"
                    " window_ms"
                )
            )
        var policy: RateLimitPolicy
        try:
            policy = RateLimitPolicy.fixed_window(
                PositiveRate(UInt64(capacity)),
                RateLimitPeriod.from_millis(PositiveRate(UInt64(window_ms))),
            )
        except def_err:
            _ = def_err
            raise WebError.configuration(String("invalid rate-limit policy"))
        return Self.create_with_policy(memory, max_buckets, policy, namespace)

    @staticmethod
    def create_token_bucket(
        memory: PreparedMemory,
        max_buckets: Int,
        capacity: Int,
        refill_tokens: Int,
        period_ms: Int64,
        namespace: StringSpan,
    ) raises WebError -> Self:
        """Create a bounded token-bucket rate limiter backed by `effect.persistence.MemoryRateLimitStore`.
        """
        if (
            max_buckets <= 0
            or capacity <= 0
            or refill_tokens <= 0
            or period_ms <= Int64(0)
        ):
            raise WebError.configuration(
                String("token-bucket RateLimiter requires positive bounds")
            )
        var policy: RateLimitPolicy
        try:
            policy = RateLimitPolicy.token_bucket(
                PositiveRate(UInt64(capacity)),
                PositiveRate(UInt64(refill_tokens)),
                RateLimitPeriod.from_millis(PositiveRate(UInt64(period_ms))),
            )
        except def_err:
            _ = def_err
            raise WebError.configuration(String("invalid token-bucket policy"))
        return Self.create_with_policy(memory, max_buckets, policy, namespace)

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self._store.try_clone(),
            self._core.policy(),
            self._namespace.try_clone(),
            self._memory.try_clone(),
        )

    def policy(self) -> RateLimitPolicy:
        return self._core.policy()

    def core_limiter(self) -> CoreRateLimiter[_WebRateLimitDomain]:
        """Expose the underlying `effect.persistence.RateLimiter` rule descriptor.
        """
        return self._core.copy()

    def acquire_with_store_effect[
        R: HasMemory & HasRateLimitStore,
        T: Movable & Deinitable,
        map: def(var RateLimitError[R.Store.Error]) thin -> T,
    ](
        self,
        construction: EffectConstruction[T, R],
        partition_key: StringSpan,
        now_ms: Int64,
        cost: Int,
    ) raises WebError -> Effect[CoreRateLimitDecision, T, R]:
        """Acquire through `R`'s `HasRateLimitStore` using `effect.persistence.RateLimiter.acquire_mapped`.
        """
        if cost <= 0:
            raise WebError.configuration(String("rate limit cost must be > 0"))
        var pos_cost: PositiveRate
        try:
            pos_cost = PositiveRate(UInt64(cost))
        except def_err:
            _ = def_err
            raise WebError.configuration(String("rate limit cost must be > 0"))
        var stable_key: StableKey[_WebRateLimitDomain]
        try:
            stable_key = StableKey[_WebRateLimitDomain].new(
                self._namespace, partition_key, self._memory
            )
        except kerr:
            if case .some(mem_err) = kerr.memory:
                raise WebError.memory(mem_err)
            raise WebError.configuration(String("invalid rate-limit key"))
        return self._core.acquire_mapped[R, T, map](
            construction, stable_key^, UtcMillis(now_ms), pos_cost
        )

    def acquire(
        self, partition_key: StringSpan, now_ms: Int64, cost: Int
    ) raises WebError -> RateLimitDecision:
        """Acquire tokens from `MemoryRateLimitStore`, propagating all storage/clock/capacity errors cleanly.
        """
        if cost <= 0:
            raise WebError.configuration(String("rate limit cost must be > 0"))
        var pos_cost: PositiveRate
        try:
            pos_cost = PositiveRate(UInt64(cost))
        except def_err:
            _ = def_err
            raise WebError.configuration(String("rate limit cost must be > 0"))
        var stable_key: StableKey[_WebRateLimitDomain]
        try:
            stable_key = StableKey[_WebRateLimitDomain].new(
                self._namespace, partition_key, self._memory
            )
        except kerr:
            if case .some(mem_err) = kerr.memory:
                raise WebError.memory(mem_err)
            raise WebError.configuration(String("invalid rate-limit key"))
        var ready: MemoryRateLimitStore.Acquire
        try:
            ready = self._store.acquire(
                stable_key^.into_bytes(),
                self._core.policy(),
                UtcMillis(now_ms),
                pos_cost,
                self._memory,
            )
        except mem_err:
            raise WebError.memory(mem_err)
        if not ready.result:
            raise WebError.defect(
                String("rate-limit store returned empty acquire result")
            )
        var exit = ready.result.take()
        try:
            var core_dec = exit^.take()
            return RateLimitDecision.from_core(core_dec)
        except reason:
            raise reason.visit[WebError](
                _rl_err_from_expected,
                _rl_err_from_refusal,
                _rl_err_from_interrupted,
                _rl_err_from_provider,
                _rl_err_from_defect,
                _rl_err_from_finalized,
            )


struct _EnforceRateCap[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasClock & HasMemory & Deinitable,
](Movable, UnsafeAuditedCapture):
    var limiter: RateLimiter
    var key: String
    var cost: Int
    var allowed_eff: Effect[Self.A, Self.E, Self.R]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()
        require_owned_capture[Self.R]()

    def __init__(
        out self,
        var limiter: RateLimiter,
        var key: String,
        cost: Int,
        var allowed_eff: Effect[Self.A, Self.E, Self.R],
    ):
        self.limiter = limiter^
        self.key = key^
        self.cost = cost
        self.allowed_eff = allowed_eff^

    def into_parts(
        deinit self,
    ) -> Tuple[RateLimiter, String, Int, Effect[Self.A, Self.E, Self.R]]:
        return self.limiter^, self.key^, self.cost, self.allowed_eff^


def _exec_enforce_rate[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasClock & HasMemory & Deinitable,
    on_denied: def(RateLimitDecision) thin -> E,
    on_web_error: def(var WebError) thin -> E,
    on_memory: def(MemoryError) thin -> E,
](
    var cap: _EnforceRateCap[A, E, R], var unused: NoneType, mut env: R
) -> Effect[A, E, R]:
    _ = unused
    var limiter, key, cost, allowed_eff = cap^.into_parts()
    var now_ms = Int64(env.clock().now().as_milliseconds())
    var decision: RateLimitDecision
    try:
        decision = limiter.acquire(StringSpan(key), now_ms, cost)
    except err:
        _ = allowed_eff^
        var mem: PreparedMemory
        try:
            mem = env.memory().try_clone()
        except mem_err:
            return Effect[A, E, R].refused(mem_err^, on_memory)
        return Effect[A, E, R].fail_once[on_memory](on_web_error(err^), mem)
    if not decision.allowed:
        _ = allowed_eff^
        var mem: PreparedMemory
        try:
            mem = env.memory().try_clone()
        except mem_err:
            return Effect[A, E, R].refused(mem_err^, on_memory)
        return Effect[A, E, R].fail_once[on_memory](on_denied(decision), mem)
    return allowed_eff^


def enforce_rate[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasClock & HasMemory & Deinitable,
    on_denied: def(RateLimitDecision) thin -> E,
    on_web_error: def(var WebError) thin -> E,
    on_memory: def(MemoryError) thin -> E,
](
    construction: EffectConstruction[E, R],
    limiter: RateLimiter,
    var partition_key: String,
    cost: Int,
    var allowed: Effect[A, E, R],
) raises MemoryError -> Effect[A, E, R]:
    """Enforce rate limiting using `env.clock()` from `R` before executing `allowed` (atomic once-consumed capture).
    """
    var cloned = limiter.try_clone()
    var mem = construction.memory().try_clone()
    var unit_eff = Effect[NoneType, E, R].succeed[on_memory](NoneType(), mem)
    return unit_eff^.flat_map_once_with_storage[
        _EnforceRateCap[A, E, R],
        A,
        _exec_enforce_rate[A, E, R, on_denied, on_web_error, on_memory],
    ](
        construction,
        _EnforceRateCap[A, E, R](cloned^, partition_key^, cost, allowed^),
    )
