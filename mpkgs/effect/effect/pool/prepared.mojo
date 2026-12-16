"""Reusable Pool construction with independently provisioned physical domains."""
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..core.computation import Effect, HasMemory
from ..core.outcome import Outcome, FailureReason, CleanupRecord
from ..concurrent.semaphore import SemaphoreError
from ..memory.storage import PreparedMemory, MemoryError, SharedSlot
from ..runtime.max_cpu import HasMAXTaskProvider
from ..time.schedule import HasClock, Duration
from .resource import Pool, HasPoolScope, _install_pool
from .lifecycle import _Entry
from .storage import PreparedPoolStorage
from .native import NativePoolTasks
from .native_lifecycle import _prepare_native_lifecycle


@fieldwise_init
struct _Capture[
    T: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    Validate: def(T) -> Effect[Bool, E, R],
    Dispose: def(var T) -> Effect[NoneType, E, R],
](Movable, UnsafeAuditedCapture):
    var policy: SharedSlot[PreparedPoolStorage[Self.E]]
    var create: SharedSlot[Effect[Self.T, Self.E, Self.R]]
    var validate: SharedSlot[Self.Validate]
    var dispose: SharedSlot[Self.Dispose]
    var idle_ttl: Optional[Duration]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()
        require_owned_capture[Self.E]()
        require_owned_capture[Self.R]()
        require_owned_capture[Self.Validate]()
        require_owned_capture[Self.Dispose]()


def _make[
    T: Movable & Deinitable,
    Services: HasMemory & HasClock & HasMAXTaskProvider & Deinitable,
    BusinessR: HasMemory & Deinitable,
    RunR: HasPoolScope & HasClock & HasMAXTaskProvider,
    Validate: def(T) -> Effect[Bool, RunR.E, BusinessR],
    Dispose: def(var T) -> Effect[NoneType, RunR.E, BusinessR],
    make_services: def(RunR) thin raises MemoryError -> Services,
    make_business: def(Services) thin raises MemoryError -> BusinessR,
    on_memory: def(MemoryError) thin -> RunR.E,
](
    capture: _Capture[T, RunR.E, BusinessR, Validate, Dispose], mut env: RunR
) -> Outcome[Pool[T, RunR.E], FailureReason[RunR.E]]:
    var pool: Pool[T, RunR.E]
    var controls: PreparedMemory
    try:
        controls = env.memory().try_clone()
        ref policy = capture.policy.value()
        if not controls._shares_allocation(
            policy.memory
        ) or not capture.create._shares_allocation(controls):
            raise MemoryError(MemoryError.ControlPoolAlias)
        var roles = policy._provision[T](controls)
        var services = make_services(env)
        if not controls._shares_allocation(services.memory()):
            raise MemoryError(MemoryError.ControlPoolAlias)
        var launcher = NativePoolTasks[Services, RunR.E].prepare(services^)
        var creation = capture.create.try_clone()
        var validation = capture.validate.try_clone()
        var disposal = capture.dispose.try_clone()

        def validate(
            value: T,
        ) {var validation^} -> Effect[Bool, RunR.E, BusinessR]:
            return validation.value()(value)

        def dispose(
            var value: T,
        ) {var disposal^} -> Effect[NoneType, RunR.E, BusinessR]:
            return disposal.value()(value^)

        var lifecycle = _prepare_native_lifecycle[
            T,
            RunR.E,
            Services,
            BusinessR,
            type_of(validate),
            type_of(dispose),
            make_business,
            on_memory,
        ](
            controls,
            launcher^,
            creation^,
            validate^,
            dispose^,
            policy.capacity,
            on_error=policy.on_error,
        )

        def empty(index: Int) -> _Entry[T, RunR.E]:
            return _Entry[T, RunR.E]()

        var resources = roles.resources.take().prepare_pool[_Entry[T, RunR.E]](
            empty
        )
        var sealed = roles.plan.take()._seal_backing()
        _ = sealed^
        var shutdown = roles.cleanup_shutdown.value().reserve_failures(controls)
        pool = Pool[T, RunR.E]._prepare_lazy_policy(
            resources^,
            controls,
            lifecycle^,
            capture.idle_ttl,
            shutdown_cleanup=shutdown^,
        )
        var state = pool._unsafe_state._unsafe_mut_pointer()
        # The pool has not been published, so no other operation can see a
        # partially installed domain selection.
        state[].observer_limit = policy.waiters
        state[].on_error = roles.on_error
        state[].lease_controls_memory = roles.lease_controls.take()
        state[].waiters_memory = roles.waiters.take()
        state[].lease_observers_memory = roles.lease_observers.take()
        state[].population_calls_memory = roles.population_calls.take()
        state[].population_controls_memory = roles.population_controls.take()
        state[].population_rows_memory = roles.population_rows.take()
        state[].cleanup_config = roles.cleanup_work.take()
        state[].shutdown_cleanup_config = roles.cleanup_shutdown.take()
        state[].shutdown_accumulator = (
            state[].finish_cleanup.take().into_accumulator()
        )
    except error:
        return Outcome[Pool[T, RunR.E], FailureReason[RunR.E]].failure(
            FailureReason[RunR.E].expected(
                capture.policy.value().on_error(
                    SemaphoreError(SemaphoreError.memory_refused, error^)
                )
            )
        )
    return _install_pool[T, RunR](pool^, controls, env)


def make_with_prepared_storage[
    T: Movable & Deinitable,
    Services: HasMemory & HasClock & HasMAXTaskProvider & Deinitable,
    BusinessR: HasMemory & Deinitable,
    RunR: HasPoolScope & HasClock & HasMAXTaskProvider,
    Validate: def(T) -> Effect[Bool, RunR.E, BusinessR],
    Dispose: def(var T) -> Effect[NoneType, RunR.E, BusinessR],
    make_services: def(RunR) thin raises MemoryError -> Services,
    make_business: def(Services) thin raises MemoryError -> BusinessR,
    on_memory: def(MemoryError) thin -> RunR.E,
](
    var policy: PreparedPoolStorage[RunR.E],
    idle_ttl: Optional[Duration],
    var create: Effect[T, RunR.E, BusinessR],
    var validate: Validate,
    var dispose: Dispose,
    mut construction: PreparedMemory,
) -> Effect[Pool[T, RunR.E], RunR.E, RunR]:
    """Each execution provisions independent bounded domains before publication.
    """
    comptime Capture = _Capture[T, RunR.E, BusinessR, Validate, Dispose]
    Capture.audit_capture()
    require_owned_capture[Services]()
    try:
        var retained = create._try_clone_preserving_refusal(construction)
        _ = create^
        var policy_owner = (
            construction.reserve[PreparedPoolStorage[RunR.E]]()
            .initialize(policy^)
            .share()
        )
        var create_owner = (
            construction.reserve[Effect[T, RunR.E, BusinessR]]()
            .initialize(retained^)
            .share()
        )
        var validation = (
            construction.reserve[Validate]().initialize(validate^).share()
        )
        var disposal = (
            construction.reserve[Dispose]().initialize(dispose^).share()
        )
        var capture = Capture(
            policy_owner^, create_owner^, validation^, disposal^, idle_ttl
        )
        return Effect[Pool[T, RunR.E], RunR.E, RunR].leaf_reason[
            Capture,
            _make[
                T,
                Services,
                BusinessR,
                RunR,
                Validate,
                Dispose,
                make_services,
                make_business,
                on_memory,
            ],
            on_memory,
        ](capture^, construction)
    except error:
        return Effect[Pool[T, RunR.E], RunR.E, RunR].refused(error^, on_memory)
