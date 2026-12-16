"""Cold pool installation with owning clock/task services and independent workers."""
from ..core.computation import Effect, HasMemory
from ..core.outcome import CleanupRecord
from ..memory.storage import (
    PreparedMemory,
    MemoryError,
    Region,
    RegionKey,
    SlotPool,
)
from ..runtime.max_cpu import HasMAXTaskProvider
from ..time.schedule import HasClock, Duration
from .resource import Pool, PoolCapacity, HasPoolScope, _pool_installation
from .lifecycle import _Entry
from .native import NativePoolTasks
from .native_lifecycle import _prepare_native_lifecycle


def make[
    T: Movable & Deinitable,
    Services: HasMemory & HasClock & HasMAXTaskProvider & Deinitable,
    BusinessR: HasMemory & Deinitable,
    RunR: HasPoolScope,
    Tag: AnyType,
    Validate: def(T) -> Effect[Bool, RunR.E, BusinessR],
    Dispose: def(var T) -> Effect[NoneType, RunR.E, BusinessR],
    make_business: def(Services) thin raises MemoryError -> BusinessR,
    on_memory: def(MemoryError) thin -> RunR.E,
](
    var region: Region[Tag],
    controls: PreparedMemory,
    var services: Services,
    capacity: PoolCapacity,
    idle_ttl: Optional[Duration],
    var create: Effect[T, RunR.E, BusinessR],
    var validate: Validate,
    var dispose: Dispose,
    mut construction: PreparedMemory,
) -> Effect[Pool[T, RunR.E], RunR.E, RunR]:
    """Own the clock/spawner and launch each lifecycle command with checked ChildR.

    Region and services must come from the same physical application allocation.
    The region is the actual finite backing; an unbounded logical policy never
    enables fallback allocation. All empty entries, callbacks and command cells
    are prepared before the installing scope publishes the pool.
    """
    try:
        if not controls._shares_allocation(services.memory()):
            raise MemoryError(MemoryError.ControlPoolAlias)
        if not controls._shares_allocation(region.select(RegionKey[Tag]())):
            raise MemoryError(MemoryError.ControlPoolAlias)
        var count = region.select(RegionKey[Tag]()).usage().capacity
        if count == 0:
            raise MemoryError(MemoryError.NoSlot, 1, 0)
        if case .some(bound) = capacity.bound:
            if bound <= 0:
                raise MemoryError(MemoryError.InvalidRange)
        var recipe_slot = controls.reserve[Effect[T, RunR.E, BusinessR]]()
        var recipe_owner = recipe_slot^.initialize(create^).share()
        var launcher = NativePoolTasks[Services, RunR.E].prepare(services^)
        var resources: SlotPool[_Entry[T, RunR.E]]

        def empty(
            index: Int,
        ) raises MemoryError {controls} -> _Entry[T, RunR.E]:
            var cleanup = controls.reserve[CleanupRecord[RunR.E]]()
            var recovery = controls.reserve[CleanupRecord[RunR.E]]()
            return _Entry[T, RunR.E](cleanup^, recovery^)

        resources = region^.prepare_pool[_Entry[T, RunR.E]](empty)
        var lifecycle = _prepare_native_lifecycle[
            T,
            RunR.E,
            Services,
            BusinessR,
            Validate,
            Dispose,
            make_business,
            on_memory,
        ](controls, launcher^, recipe_owner^, validate^, dispose^, count)
        var pool = Pool[T, RunR.E]._prepare_lazy_policy(
            resources^, controls, lifecycle^, idle_ttl
        )
        pool._unsafe_state._unsafe_mut_pointer()[].prepared = False
        pool._configure_capacity(
            capacity.bound.or_else(0), unbounded=not Bool(capacity.bound)
        )
        return _pool_installation[T, RunR, on_memory](
            pool^, controls, construction
        )
    except error:
        return Effect[Pool[T, RunR.E], RunR.E, RunR].refused(error^, on_memory)


from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..core.outcome import Outcome, FailureReason, Refusal
from ..memory.storage import SharedSlot
from .resource import _install_pool


@fieldwise_init
struct _ReusablePoolCapture[
    T: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    Validate: def(T) -> Effect[Bool, E, R],
    Dispose: def(var T) -> Effect[NoneType, E, R],
](Movable, UnsafeAuditedCapture):
    var create: SharedSlot[Effect[Self.T, Self.E, Self.R]]
    var validate: SharedSlot[Self.Validate]
    var dispose: SharedSlot[Self.Dispose]
    var capacity: PoolCapacity
    var idle_ttl: Optional[Duration]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.T]()
        require_owned_capture[Self.E]()
        require_owned_capture[Self.R]()
        require_owned_capture[Self.Validate]()
        require_owned_capture[Self.Dispose]()


def _make_reusable[
    T: Movable & Deinitable,
    Services: HasMemory & HasClock & HasMAXTaskProvider & Deinitable,
    BusinessR: HasMemory & Deinitable,
    RunR: HasPoolScope & HasClock & HasMAXTaskProvider,
    Validate: def(T) -> Effect[Bool, RunR.E, BusinessR],
    Dispose: def(var T) -> Effect[NoneType, RunR.E, BusinessR],
    make_services: def(RunR) thin raises MemoryError -> Services,
    select_resources: def(RunR) thin raises MemoryError -> PreparedMemory,
    make_business: def(Services) thin raises MemoryError -> BusinessR,
    on_memory: def(MemoryError) thin -> RunR.E,
](
    capture: _ReusablePoolCapture[T, RunR.E, BusinessR, Validate, Dispose],
    mut env: RunR,
) -> Outcome[Pool[T, RunR.E], FailureReason[RunR.E]]:
    var controls: PreparedMemory
    var pool: Pool[T, RunR.E]
    try:
        controls = env.memory().try_clone()
        if not capture.create._shares_allocation(controls):
            raise MemoryError(MemoryError.ControlPoolAlias)
        var resource_memory = select_resources(env)
        if not controls._shares_allocation(resource_memory):
            raise MemoryError(MemoryError.ControlPoolAlias)
        var services = make_services(env)
        if not controls._shares_allocation(services.memory()):
            raise MemoryError(MemoryError.ControlPoolAlias)
        var launcher = NativePoolTasks[Services, RunR.E].prepare(services^)
        var create = capture.create.try_clone()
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
        ](controls, launcher^, create^, validate^, dispose^, -1)
        pool = Pool[T, RunR.E]._prepare_dynamic_policy(
            resource_memory, controls, lifecycle^, capture.idle_ttl
        )
        pool._configure_capacity(
            capture.capacity.bound.or_else(0),
            unbounded=not Bool(capture.capacity.bound),
        )
    except error:
        return Outcome[Pool[T, RunR.E], FailureReason[RunR.E]].failure(
            FailureReason[RunR.E].refused(
                Refusal(error.requested, error.available, 0, error.code)
            )
        )
    return _install_pool[T, RunR](pool^, controls, env)


def make[
    T: Movable & Deinitable,
    Services: HasMemory & HasClock & HasMAXTaskProvider & Deinitable,
    BusinessR: HasMemory & Deinitable,
    RunR: HasPoolScope & HasClock & HasMAXTaskProvider,
    Validate: def(T) -> Effect[Bool, RunR.E, BusinessR],
    Dispose: def(var T) -> Effect[NoneType, RunR.E, BusinessR],
    make_services: def(RunR) thin raises MemoryError -> Services,
    select_resources: def(RunR) thin raises MemoryError -> PreparedMemory,
    make_business: def(Services) thin raises MemoryError -> BusinessR,
    on_memory: def(MemoryError) thin -> RunR.E,
](
    capacity: PoolCapacity,
    idle_ttl: Optional[Duration],
    var create: Effect[T, RunR.E, BusinessR],
    var validate: Validate,
    var dispose: Dispose,
    mut construction: PreparedMemory,
) -> Effect[Pool[T, RunR.E], RunR.E, RunR]:
    """Reusable ordinary construction; each run owns a fresh internal scope.

    The explicit service factory retains selected R capabilities without copying
    R itself. Entries and ordinary metadata grow only through those R regions;
    no fixed resource inventory is consumed by constructing this recipe.
    """
    comptime Capture = _ReusablePoolCapture[
        T, RunR.E, BusinessR, Validate, Dispose
    ]
    Capture.audit_capture()
    require_owned_capture[Services]()
    try:
        var promoted = create._try_clone_preserving_refusal(construction)
        var create_slot = construction.reserve[Effect[T, RunR.E, BusinessR]]()
        var validate_slot = construction.reserve[Validate]()
        var dispose_slot = construction.reserve[Dispose]()
        var captured = Capture(
            create_slot^.initialize(promoted^).share(),
            validate_slot^.initialize(validate^).share(),
            dispose_slot^.initialize(dispose^).share(),
            capacity,
            idle_ttl,
        )
        return Effect[Pool[T, RunR.E], RunR.E, RunR].leaf_reason[
            Capture,
            _make_reusable[
                T,
                Services,
                BusinessR,
                RunR,
                Validate,
                Dispose,
                make_services,
                select_resources,
                make_business,
                on_memory,
            ],
            on_memory,
        ](captured^, construction)
    except error:
        return Effect[Pool[T, RunR.E], RunR.E, RunR].refused(error^, on_memory)
