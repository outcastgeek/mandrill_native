"""Zero-socket Pyramid test harness (`MerTestHarness`, `test_config`, `MerTestFailurePolicy`,
`run_test_effect_exit`, `run_test_effect`) for `@mpkgs/mer` (`mer.testing.test_config`).

Drives `Effect[MerResponse, MerError[E], DummyTestEnv]` programs completely in-process through
`mpkgs/effect`'s `start_raw_effect` / `start_effect` (`owned_run` admission paths) inside
consumer-owned regional `MerDummyMemory` — zero sockets, zero Tokio runtime, zero Rust FFI,
zero magic numbers, and exact `check_zero_leaks() == 0` verification.
"""

from effect import (
    AtomicRef,
    CACHE_LINE_ALIGNMENT,
    Defect,
    Effect,
    EffectOperation,
    Exit,
    FailurePolicy,
    FailureReason,
    Finalization,
    HasMemory,
    MemoryError,
    Outcome,
    ProviderFailure,
    RawEffectOperation,
    Refusal,
    RunDriver,
    RunObserver,
    start_effect,
    start_raw_effect,
)
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from effect.core.outcome import OutcomeStatus
from ..config import (
    MerConfigSpec,
    MerIntrospector,
    env_effect_construction,
    validate_committed_config,
)
from ..events import (
    ApplicationCreatedEvent,
    MerCallbackQueue,
    MerSubscriberRegistry,
    NewRequestEvent,
    NewResponseEvent,
    attach_callbacks,
)
from ..http import HttpError, MerError, MerRequest, MerResponse
from ..routing import MerRouteMatchResult, MerUrlDispatcher
from ..tweens import (
    ExceptionResolverFn,
    ExceptionViewDispatchFn,
    SyncExceptionRecoveryFn,
    excview_tween,
    excview_tween_with_dispatcher,
    excview_tween_with_resolver,
    excview_tween_with_sync,
    wrap_request_lifecycle_ensuring,
)
from ..views import MerEnvHandler, MerExceptionDispatcher, MerHandler
from .dummy_request import (
    DummyRequest,
    DummyTestEnv,
    MerDummyMemory,
    make_dummy_request,
    read_trace_entries,
)


# ---------------------------------------------------------------------------
# 1. Exhaustive Test FailurePolicy (`MerTestFailurePolicy[DomainE]`)
# ---------------------------------------------------------------------------


struct MerTestFailurePolicy[DomainE: Movable & Deinitable = NoneType](
    Copyable, FailurePolicy, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    """Exhaustive `FailurePolicy` classifying runtime failure channels into `MerError[DomainE]`
    for pure-Mojo `mer.testing` runs.
    """

    comptime E = MerError[Self.DomainE]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.DomainE]()

    def __init__(out self):
        pass

    def refusal(self, var reason: Refusal) -> Self.E:
        var mem_err = reason.memory_error()
        _ = reason^
        return MerError[Self.DomainE].from_memory(mem_err)

    def interruption(self) -> Self.E:
        return MerError[Self.DomainE].http(
            HttpError.service_unavailable(String("interrupted"))
        )

    def provider_failure(self, reason: ProviderFailure) -> Self.E:
        _ = reason
        return MerError[Self.DomainE].http(
            HttpError.service_unavailable(String("provider_failure"))
        )

    def defect(self, var reason: Defect) -> Self.E:
        _ = reason^
        return MerError[Self.DomainE].http(
            HttpError.internal_server_error(String("defect"))
        )

    def finalization(self, var reason: Finalization[Self.E]) -> Self.E:
        _ = reason^
        return MerError[Self.DomainE].http(
            HttpError.internal_server_error(String("finalization"))
        )


# ---------------------------------------------------------------------------
# 2. Pure-Mojo Zero-Socket Effect Runners (`start_raw_effect` / `start_effect`)
# ---------------------------------------------------------------------------


def run_test_effect_exit[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
](var effect: Effect[A, E, R], var env: R,) -> Exit[A, E]:
    """Drive any pure-Mojo `Effect[A, E, R]` through `start_raw_effect` (`owned_run` raw-`Exit`
    admission path) to completion, releasing driver and observer slots immediately on return.
    """
    var started = start_raw_effect(effect^, env^)
    var driver: RunDriver[RawEffectOperation[A, E, R]]
    var observer: RunObserver[A, FailureReason[E]]
    try:
        driver, observer = started^.take()
    except reason:
        return Exit[A, E].failure(reason^)

    while not driver.poll():
        pass
    _ = driver^

    var settled = observer.poll()
    _ = observer^
    if settled:
        return settled.take()
    return Exit[A, E].failure(FailureReason[E].interrupted())


def run_test_effect[
    A: Movable & Deinitable,
    DomainE: Movable & Deinitable,
    R: HasMemory & Deinitable,
](
    var effect: Effect[A, MerError[DomainE], R],
    var env: R,
) -> Outcome[
    A, MerError[DomainE]
]:
    """Drive `Effect[A, MerError[DomainE], R]` through `start_effect` with `MerTestFailurePolicy`.
    """
    var started = start_effect(MerTestFailurePolicy[DomainE](), effect^, env^)
    var driver: RunDriver[EffectOperation[A, R, MerTestFailurePolicy[DomainE]]]
    var observer: RunObserver[A, MerError[DomainE]]
    try:
        driver, observer = started^.take()
    except err:
        return Outcome[A, MerError[DomainE]].failure(err^)

    while not driver.poll():
        pass
    _ = driver^

    var settled = observer.poll()
    _ = observer^
    if settled:
        return settled.take()
    return Outcome[A, MerError[DomainE]].failure(
        MerTestFailurePolicy[DomainE]().interruption()
    )


def expect_exit_ok[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
](var exit: Exit[A, E]) raises -> A:
    """Unwrap a successful `Exit[A, E]` inside a raising test, converting any `FailureReason[E]`
    (which is not `Writable`) into a descriptive `Error`.
    """
    try:
        return exit^.take()
    except reason:
        var status = OutcomeStatus.of_reason[E](reason)
        _ = reason^
        raise Error(String("unexpected failed Exit: ") + String(status))


def _adapt_req_handler_to_env[
    E: Movable & Deinitable,
    Handler: MerHandler[E, DummyTestEnv],
](mut env: DummyTestEnv) -> Effect[MerResponse, MerError[E], DummyTestEnv]:
    return Handler(env.mer_request())


# ---------------------------------------------------------------------------
# 3. Zero-Socket Pyramid Test Harness (`MerTestHarness[Cfg, E]`)
# ---------------------------------------------------------------------------


struct MerTestHarness[
    Cfg: MerConfigSpec,
    E: Movable & Deinitable = NoneType,
](Movable, UnsafeAuditedCapture):
    """Zero-socket Pyramid test runner (`test_config[Cfg](...)`) owning compiled URL and
    exception dispatchers, a lifecycle `MerSubscriberRegistry`, and a regional
    `MerDummyMemory` arena.
    """

    comptime Introspector = MerIntrospector[
        Self.Cfg.ActionsType, Self.Cfg.ExtensionsMask
    ]

    var dispatcher: MerUrlDispatcher
    var exceptions: MerExceptionDispatcher
    var subscribers: MerSubscriberRegistry
    var memory: MerDummyMemory

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()
        MerUrlDispatcher.audit_capture()
        MerExceptionDispatcher.audit_capture()
        MerSubscriberRegistry.audit_capture()
        MerDummyMemory.audit_capture()

    def __init__(
        out self,
        *,
        control_slots: Int,
        control_slot_bytes: Int,
        payload_slots: Int,
        payload_slot_bytes: Int,
        alignment: Int = CACHE_LINE_ALIGNMENT,
    ) raises MerError[Self.E]:
        validate_committed_config[
            Self.Cfg.ActionsType, Self.Cfg.ExtensionsMask
        ]()
        self.dispatcher = MerUrlDispatcher.from_config[Self.Cfg, Self.E]()
        self.exceptions = MerExceptionDispatcher.from_config[Self.Cfg]()
        self.subscribers = MerSubscriberRegistry()
        try:
            self.memory = MerDummyMemory(
                control_slots=control_slots,
                control_slot_bytes=control_slot_bytes,
                payload_slots=payload_slots,
                payload_slot_bytes=payload_slot_bytes,
                alignment=alignment,
            )
        except mem_err:
            raise MerError[Self.E].from_memory(mem_err)

    def __init__(
        out self,
        var memory: MerDummyMemory,
    ) raises MerError[Self.E]:
        validate_committed_config[
            Self.Cfg.ActionsType, Self.Cfg.ExtensionsMask
        ]()
        self.dispatcher = MerUrlDispatcher.from_config[Self.Cfg, Self.E]()
        self.exceptions = MerExceptionDispatcher.from_config[Self.Cfg]()
        self.subscribers = MerSubscriberRegistry()
        self.memory = memory^

    @staticmethod
    def introspector() -> Self.Introspector:
        validate_committed_config[
            Self.Cfg.ActionsType, Self.Cfg.ExtensionsMask
        ]()
        return Self.Introspector()

    # -----------------------------------------------------------------------
    # Request, Trace & Route Helpers
    # -----------------------------------------------------------------------

    def make_request(
        self,
        method: String,
        path: String,
        query_string: String = String(""),
        scheme: String = String("http"),
        host: String = String("localhost"),
    ) raises MemoryError -> MerRequest:
        return make_dummy_request(
            method,
            path,
            self.memory.control_memory(),
            self.memory.payload_allocator(),
            query_string=query_string,
            scheme=scheme,
            host=host,
        )

    def dummy_request(
        self,
        method: String,
        path: String,
        query_string: String = String(""),
        scheme: String = String("http"),
        host: String = String("localhost"),
    ) raises MemoryError -> DummyRequest:
        return DummyRequest(
            method,
            path,
            self.memory.control_memory(),
            self.memory.payload_allocator(),
            query_string=query_string,
            scheme=scheme,
            host=host,
        )

    def prepare_trace(self) raises MemoryError -> AtomicRef[List[String]]:
        return self.memory.prepare_trace()

    @staticmethod
    def read_trace(trace: AtomicRef[List[String]]) -> List[String]:
        return read_trace_entries(trace)

    def _make_env_for_invoke(
        self,
        var trace: Optional[AtomicRef[List[String]]],
        max_render_bytes: Int = 0,
        max_problem_bytes: Int = 0,
    ) raises -> DummyTestEnv:
        try:
            return self.memory.make_env(
                trace^,
                max_render_bytes=max_render_bytes,
                max_problem_bytes=max_problem_bytes,
            )
        except mem_err:
            raise Error(String(mem_err))

    def dispatch_route(self, mut req: MerRequest) -> MerRouteMatchResult:
        return self.dispatcher.dispatch_request(req)

    def notify_application_created(self):
        self.subscribers.notify_application_created(
            ApplicationCreatedEvent.from_config[Self.Cfg]()
        )

    # -----------------------------------------------------------------------
    # Internal Lifecycle Settlement Helper
    # -----------------------------------------------------------------------

    def _finalize_exit(
        self,
        req: MerRequest,
        var exit: Exit[MerResponse, MerError[Self.E]],
    ) -> Exit[MerResponse, MerError[Self.E]]:
        try:
            var resp = exit^.take()
            if not req.response.is_empty():
                resp = resp^.merge_draft(req.response)
            var new_resp_ev = NewResponseEvent.from_response(
                resp, req.matched_route_name()
            )
            self.subscribers.notify_new_response(new_resp_ev, resp)
            return Exit[MerResponse, MerError[Self.E]].success(resp^)
        except reason:
            return Exit[MerResponse, MerError[Self.E]].failure(reason^)

    def _finalize_live_env_exit(
        self,
        route_name: String,
        var exit: Exit[MerResponse, MerError[Self.E]],
    ) -> Exit[MerResponse, MerError[Self.E]]:
        try:
            var resp = exit^.take()
            var new_resp_ev = NewResponseEvent.from_response(resp, route_name)
            self.subscribers.notify_new_response(new_resp_ev, resp)
            return Exit[MerResponse, MerError[Self.E]].success(resp^)
        except reason:
            return Exit[MerResponse, MerError[Self.E]].failure(reason^)

    # -----------------------------------------------------------------------
    # Pyramid Pipeline Execution (`invoke_env_handler`, `invoke_handler`, `invoke_with_excview`, etc.)
    # -----------------------------------------------------------------------

    def invoke_env_handler[
        Handler: MerEnvHandler[Self.E, DummyTestEnv]
    ](
        mut self,
        var req: MerRequest,
        var trace: Optional[AtomicRef[List[String]]] = None,
        max_render_bytes: Int = 0,
        max_problem_bytes: Int = 0,
    ) raises -> Exit[MerResponse, MerError[Self.E]]:
        """Attach `req` into a live `DummyTestEnv` (`HasMerRequest`), run `Handler(env)` wrapped
        in `wrap_request_lifecycle_ensuring` (FIFO finished callbacks + 0-leak teardown), and
        notify `NewResponse`.
        """
        _ = self.dispatcher.dispatch_request(req)
        var new_req_ev = NewRequestEvent.from_request(req)
        self.subscribers.notify_new_request(new_req_ev, req)
        var route_name = req.matched_route_name()
        var env = self._make_env_for_invoke(
            trace^,
            max_render_bytes=max_render_bytes,
            max_problem_bytes=max_problem_bytes,
        )
        var eff: Effect[MerResponse, MerError[Self.E], DummyTestEnv]
        try:
            _ = env.attach_request(req^)
            var c = env_effect_construction[Self.E, DummyTestEnv](env)
            eff = wrap_request_lifecycle_ensuring[
                MerResponse, Self.E, DummyTestEnv
            ](c, Handler(env))
        except mem_err:
            raise Error(String(mem_err))
        var exit = run_test_effect_exit(eff^, env^)
        return self._finalize_live_env_exit(route_name, exit^)

    def invoke_effect(
        mut self,
        mut req: MerRequest,
        var effect: Effect[MerResponse, MerError[Self.E], DummyTestEnv],
        var trace: Optional[AtomicRef[List[String]]] = None,
    ) raises -> Exit[MerResponse, MerError[Self.E]]:
        var env = self._make_env_for_invoke(trace^)
        var exit = run_test_effect_exit(effect^, env^)
        return self._finalize_exit(req, exit^)

    def invoke_handler[
        Handler: MerHandler[Self.E, DummyTestEnv]
    ](
        mut self,
        mut req: MerRequest,
        var trace: Optional[AtomicRef[List[String]]] = None,
    ) raises -> Exit[MerResponse, MerError[Self.E]]:
        _ = self.dispatcher.dispatch_request(req)
        var new_req_ev = NewRequestEvent.from_request(req)
        self.subscribers.notify_new_request(new_req_ev, req)
        var eff = Handler(req)
        var env = self._make_env_for_invoke(trace^)
        var exit = run_test_effect_exit(eff^, env^)
        return self._finalize_exit(req, exit^)

    def invoke_handler_with_callbacks[
        Handler: MerHandler[Self.E, DummyTestEnv]
    ](
        mut self,
        mut req: MerRequest,
        var callbacks: MerCallbackQueue[DummyTestEnv],
        var trace: Optional[AtomicRef[List[String]]] = None,
    ) raises -> Exit[MerResponse, MerError[Self.E]]:
        _ = self.dispatcher.dispatch_request(req)
        var new_req_ev = NewRequestEvent.from_request(req)
        self.subscribers.notify_new_request(new_req_ev, req)
        var eff = attach_callbacks[Self.E, DummyTestEnv](
            Handler(req), callbacks^, self.memory.control_memory()
        )
        var env = self._make_env_for_invoke(trace^)
        var exit = run_test_effect_exit(eff^, env^)
        return self._finalize_exit(req, exit^)

    def invoke_with_excview[
        Handler: MerHandler[Self.E, DummyTestEnv]
    ](
        mut self,
        var req: MerRequest,
        var trace: Optional[AtomicRef[List[String]]] = None,
    ) raises -> Exit[MerResponse, MerError[Self.E]]:
        """Execute `Handler` wrapped in lossless live-env Pyramid `excview_tween` (`EXCVIEW`)."""
        _ = self.dispatcher.dispatch_request(req)
        var new_req_ev = NewRequestEvent.from_request(req)
        self.subscribers.notify_new_request(new_req_ev, req)
        var route_name = req.matched_route_name()
        var env = self._make_env_for_invoke(trace^)
        var eff: Effect[MerResponse, MerError[Self.E], DummyTestEnv]
        try:
            _ = env.attach_request(req^)
            var c = env_effect_construction[Self.E, DummyTestEnv](env)
            eff = wrap_request_lifecycle_ensuring[
                MerResponse, Self.E, DummyTestEnv
            ](
                c,
                excview_tween[Self.E, DummyTestEnv](
                    env, _adapt_req_handler_to_env[Self.E, Handler]
                ),
            )
        except mem_err:
            raise Error(String(mem_err))
        var exit = run_test_effect_exit(eff^, env^)
        return self._finalize_live_env_exit(route_name, exit^)

    def invoke_with_excview_sync[
        Handler: MerHandler[Self.E, DummyTestEnv],
        recover: SyncExceptionRecoveryFn[Self.E],
    ](
        mut self,
        var req: MerRequest,
        var trace: Optional[AtomicRef[List[String]]] = None,
    ) raises -> Exit[MerResponse, MerError[Self.E]]:
        _ = self.dispatcher.dispatch_request(req)
        var new_req_ev = NewRequestEvent.from_request(req)
        self.subscribers.notify_new_request(new_req_ev, req)
        var route_name = req.matched_route_name()
        var env = self._make_env_for_invoke(trace^)
        var eff: Effect[MerResponse, MerError[Self.E], DummyTestEnv]
        try:
            _ = env.attach_request(req^)
            var c = env_effect_construction[Self.E, DummyTestEnv](env)
            eff = wrap_request_lifecycle_ensuring[
                MerResponse, Self.E, DummyTestEnv
            ](
                c,
                excview_tween_with_sync[Self.E, DummyTestEnv, recover](
                    env, _adapt_req_handler_to_env[Self.E, Handler]
                ),
            )
        except mem_err:
            raise Error(String(mem_err))
        var exit = run_test_effect_exit(eff^, env^)
        return self._finalize_live_env_exit(route_name, exit^)

    def invoke_with_excview_resolver[
        Handler: MerHandler[Self.E, DummyTestEnv],
        resolver: ExceptionResolverFn[Self.E, DummyTestEnv],
    ](
        mut self,
        var req: MerRequest,
        var trace: Optional[AtomicRef[List[String]]] = None,
    ) raises -> Exit[MerResponse, MerError[Self.E]]:
        _ = self.dispatcher.dispatch_request(req)
        var new_req_ev = NewRequestEvent.from_request(req)
        self.subscribers.notify_new_request(new_req_ev, req)
        var route_name = req.matched_route_name()
        var env = self._make_env_for_invoke(trace^)
        var eff: Effect[MerResponse, MerError[Self.E], DummyTestEnv]
        try:
            _ = env.attach_request(req^)
            var c = env_effect_construction[Self.E, DummyTestEnv](env)
            eff = wrap_request_lifecycle_ensuring[
                MerResponse, Self.E, DummyTestEnv
            ](
                c,
                excview_tween_with_resolver[Self.E, DummyTestEnv, resolver](
                    env, _adapt_req_handler_to_env[Self.E, Handler]
                ),
            )
        except mem_err:
            raise Error(String(mem_err))
        var exit = run_test_effect_exit(eff^, env^)
        return self._finalize_live_env_exit(route_name, exit^)

    def invoke_with_excview_dispatcher[
        Handler: MerHandler[Self.E, DummyTestEnv],
        dispatch_view: ExceptionViewDispatchFn[Self.E, DummyTestEnv],
    ](
        mut self,
        var req: MerRequest,
        max_problem_bytes: Int,
        var trace: Optional[AtomicRef[List[String]]] = None,
    ) raises -> Exit[MerResponse, MerError[Self.E]]:
        _ = self.dispatcher.dispatch_request(req)
        var new_req_ev = NewRequestEvent.from_request(req)
        self.subscribers.notify_new_request(new_req_ev, req)
        var route_name = req.matched_route_name()
        var env = self._make_env_for_invoke(
            trace^, max_problem_bytes=max_problem_bytes
        )
        var eff: Effect[MerResponse, MerError[Self.E], DummyTestEnv]
        try:
            _ = env.attach_request(req^)
            var c = env_effect_construction[Self.E, DummyTestEnv](env)
            eff = wrap_request_lifecycle_ensuring[
                MerResponse, Self.E, DummyTestEnv
            ](
                c,
                excview_tween_with_dispatcher[
                    Self.E, DummyTestEnv, dispatch_view
                ](
                    env,
                    _adapt_req_handler_to_env[Self.E, Handler],
                    self.exceptions,
                    self.dispatcher,
                    max_problem_bytes,
                ),
            )
        except mem_err:
            raise Error(String(mem_err))
        var exit = run_test_effect_exit(eff^, env^)
        return self._finalize_live_env_exit(route_name, exit^)

    def invoke_outcome[
        Handler: MerHandler[Self.E, DummyTestEnv]
    ](
        mut self,
        mut req: MerRequest,
        var trace: Optional[AtomicRef[List[String]]] = None,
    ) raises -> Outcome[MerResponse, MerError[Self.E]]:
        _ = self.dispatcher.dispatch_request(req)
        var new_req_ev = NewRequestEvent.from_request(req)
        self.subscribers.notify_new_request(new_req_ev, req)
        var eff = Handler(req)
        var env = self._make_env_for_invoke(trace^)
        var outcome = run_test_effect[MerResponse, Self.E, DummyTestEnv](
            eff^, env^
        )
        try:
            var resp = outcome^.take()
            if not req.response.is_empty():
                resp = resp^.merge_draft(req.response)
            var new_resp_ev = NewResponseEvent.from_response(
                resp, req.matched_route_name()
            )
            self.subscribers.notify_new_response(new_resp_ev, resp)
            return Outcome[MerResponse, MerError[Self.E]].success(resp^)
        except err:
            return Outcome[MerResponse, MerError[Self.E]].failure(err^)

    # -----------------------------------------------------------------------
    # Regional Zero-Leak Verification
    # -----------------------------------------------------------------------

    def check_zero_leaks(self) -> Int:
        return self.memory.assert_zero_leaks()


# ---------------------------------------------------------------------------
# 4. Pyramid `test_config` Factory Functions
# ---------------------------------------------------------------------------


def test_config[
    Cfg: MerConfigSpec,
    E: Movable & Deinitable = NoneType,
](
    *,
    control_slots: Int,
    control_slot_bytes: Int,
    payload_slots: Int,
    payload_slot_bytes: Int,
    alignment: Int = CACHE_LINE_ALIGNMENT,
) raises MerError[E] -> MerTestHarness[Cfg, E]:
    return MerTestHarness[Cfg, E](
        control_slots=control_slots,
        control_slot_bytes=control_slot_bytes,
        payload_slots=payload_slots,
        payload_slot_bytes=payload_slot_bytes,
        alignment=alignment,
    )


def test_config[
    Cfg: MerConfigSpec,
    E: Movable & Deinitable = NoneType,
](var memory: MerDummyMemory) raises MerError[E] -> MerTestHarness[Cfg, E]:
    return MerTestHarness[Cfg, E](memory^)


def test_config[
    Cfg: MerConfigSpec,
    //,
    E: Movable & Deinitable = NoneType,
](
    cfg: Cfg,
    *,
    control_slots: Int,
    control_slot_bytes: Int,
    payload_slots: Int,
    payload_slot_bytes: Int,
    alignment: Int = CACHE_LINE_ALIGNMENT,
) raises MerError[E] -> MerTestHarness[Cfg, E]:
    _ = cfg
    return MerTestHarness[Cfg, E](
        control_slots=control_slots,
        control_slot_bytes=control_slot_bytes,
        payload_slots=payload_slots,
        payload_slot_bytes=payload_slot_bytes,
        alignment=alignment,
    )
