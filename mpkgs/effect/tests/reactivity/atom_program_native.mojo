"""Native Atom bodies await the canonical tracked graph and its real scope."""
from std.builtin._coroutine import Coroutine
from std.atomic import Atomic
from std.testing import assert_equal, assert_true
from atom import id
from effect.reactivity.atom_program import AtomProgram
from effect.reactivity.atom_native.factory import NativeAtomBodyFactory
from effect.reactivity.atom_native.context import NativeAtomProgramContext
from effect.reactivity.atom_ref.context import AtomReadContext
from effect.reactivity.atom_ref.runtime import AtomRef
from effect.reactivity.atom_ref.errors import AtomRefError
from effect.reactivity.registry.runtime import AtomRegistry
from effect.core.computation import Effect, EffectConstruction, Exit, HasMemory
from effect.core.outcome import (
    Outcome,
    FailureReason,
    PrimaryOutcome,
    Defect,
    LibraryDefect,
)
from effect.core.capture import UnsafeAuditedCapture
from effect.concurrent.pub_sub import PubSubOverflow, PayloadView
from effect.concurrent.queue import BoundedQueueCapacity
from effect.memory.storage import (
    PreparedMemory,
    MemoryPlan,
    MemoryError,
    SharedSlot,
)
from effect.memory.cleanup import PreparedCleanupPool, PreparedCleanupConfig
from effect.memory.frames import RunFrames
from effect.scope.prepared import PreparedScopePool, PreparedScopeLimits
from effect.scope.execution import PreparedScopedExecution
from effect.scope.resource import ResourceBinding
from effect.scope.owner import ResourceValue
from effect.runtime.native_context import FutureContext
from effect.runtime.poll import PendingOperation, RunContext
from effect.runtime.graph_future.binding import Binding
from effect.runtime.graph_future.lane import GraphLane


@fieldwise_init
struct Reading(Movable):
    var number: Int


@fieldwise_init
struct Mapped(Movable):
    var code: Int


@fieldwise_init
struct Application(HasMemory):
    var frames: PreparedMemory
    var steps: Int

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames


def capacity(error: MemoryError) -> AtomRefError:
    return AtomRefError.memory(error)


def mapped_capacity(error: MemoryError) -> Mapped:
    return Mapped(error.code)


def map_error(var error: AtomRefError) -> Mapped:
    return Mapped(error.kind())


def step(
    unused: NoneType, mut env: Application
) -> Outcome[Reading, AtomRefError]:
    env.steps += 1
    return .success(Reading(env.steps))


def closed_lane_binding(
    unused: NoneType, mut env: Application
) -> Outcome[Binding[NoneType, AtomRefError, Application], AtomRefError]:
    try:
        var context = RunContext()
        var lane = GraphLane[Application].prepare(env.memory(), context)
        var construction = EffectConstruction[AtomRefError, Application](
            env.memory().try_clone(), capacity
        )
        var program = Effect[
            NoneType, AtomRefError, Application
        ].from_result_once_with_storage(
            construction, Outcome[NoneType, AtomRefError].success(None)
        )
        var binding = Binding[NoneType, AtomRefError, Application].prepare(
            program^, construction, lane
        )
        lane.close_and_settle(env, context)
        return .success(binding^)
    except error:
        return .failure(capacity(error))


def mapped_closed(var outcome: Exit[NoneType, AtomRefError]) -> Bool:
    try:
        _ = outcome^.take()
    except reason:
        var error: AtomRefError
        try:
            error = reason^.take_expected()
        except other:
            return False
        if error.kind() != AtomRefError.Publication:
            return False
        var publication = error.publication_error()
        return (
            Bool(publication.memory)
            and publication.memory.value().code == MemoryError.Closed
        )
    return False


def dropped_lane(var outcome: Exit[NoneType, AtomRefError]) -> Bool:
    try:
        _ = outcome^.take()
    except reason:
        try:
            var defect = reason^.take_defect()
            return defect.code == LibraryDefect.RunDriverDropped.code()
        except other:
            return False
    return False


def assert_mapped_channel(
    var original: Exit[Reading, AtomRefError],
    expected: Int,
    source: EffectConstruction[AtomRefError, Application],
    target: EffectConstruction[Mapped, Application],
    cleanup: PreparedCleanupConfig[Mapped],
    registry: AtomRegistry,
    memory: PreparedMemory,
    mut env: Application,
) raises:
    var effect = Effect[
        Reading, AtomRefError, Application
    ].from_exit_once_with_storage(source, original^)
    var program = AtomProgram[Reading, AtomRefError, Application].from_effect(
        source, effect^
    )
    var mapped = program^.map_error[Mapped](target, cleanup, map_error)
    var outcome = mapped.evaluate(
        AtomReadContext.new(registry.try_clone(), memory)
    )._unsafe_run_exit(env)
    try:
        _ = outcome^.take()
    except reason:
        if expected > 0:
            var error: Mapped
            try:
                error = reason^.take_expected()
            except other:
                raise Error("expected channel changed")
            assert_equal(error.code, expected)
        elif expected == -1:
            var defect: Defect
            try:
                defect = reason^.take_defect()
            except other:
                raise Error("defect channel changed")
            assert_equal(defect.code, 771)
        else:
            assert_true(reason.is_interrupted())
        return
    raise Error("failed AtomProgram became successful")


@fieldwise_init
struct Release(PendingOperation):
    comptime A = NoneType
    comptime E = FailureReason[AtomRefError]
    var calls: SharedSlot[Atomic[Int]]
    var done: Bool

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[NoneType, Self.E]]:
        if self.done:
            return None
        self.done = True
        _ = self.calls._unsafe_mut_pointer()[].fetch_add(1)
        return Outcome[NoneType, Self.E].success(None)

    def cancelled(self) -> Self.E:
        return .interrupted()

    def driver_lost(self) -> Self.E:
        return .interrupted()


def release(
    calls: SharedSlot[Atomic[Int]],
    var value: Reading,
    primary: PrimaryOutcome[AtomRefError],
) raises FailureReason[AtomRefError] -> Release:
    try:
        return Release(calls.try_clone(), False)
    except error:
        raise FailureReason[AtomRefError].expected(AtomRefError.memory(error))


@fieldwise_init
struct Body(NativeAtomBodyFactory, UnsafeAuditedCapture):
    comptime Value = Reading
    comptime Error = AtomRefError
    comptime Environment = Application
    var source: AtomRef[Reading]
    var releases: SharedSlot[Atomic[Int]]

    @staticmethod
    def audit_capture():
        pass

    def make(
        ref self,
        ref context: NativeAtomProgramContext[AtomRefError, Application],
        mut native: FutureContext,
    ) raises MemoryError -> Coroutine[
        Exit[Reading, AtomRefError],
        origin_of(self, context, native)._mlir_origin,
    ]:
        return invoke(self, context, native)


__async def invoke(
    ref body: Body,
    ref context: NativeAtomProgramContext[AtomRefError, Application],
    mut native: FutureContext,
) -> Exit[Reading, AtomRefError]:
    var refused = Binding[NoneType, AtomRefError, Application].refused(
        MemoryError(MemoryError.Closed), capacity
    )
    __await refused
    try:
        assert_true(mapped_closed(refused.take_exit()))
    except error:
        return .failure(
            FailureReason[AtomRefError].defected(
                Defect.static_message(
                    "closed storage bypassed capacity mapping"
                )
            )
        )
    var make_closed = context.bind(
        Effect[
            Binding[NoneType, AtomRefError, Application],
            AtomRefError,
            Application,
        ]._leaf_with_storage[NoneType, closed_lane_binding](
            context.graph.construction, None
        )
    )
    __await make_closed
    var closed: Binding[NoneType, AtomRefError, Application]
    try:
        closed = make_closed.take_exit()^.take()
    except reason:
        return .failure(reason^)
    __await closed
    try:
        assert_true(dropped_lane(closed.take_exit()))
    except error:
        return .failure(
            FailureReason[AtomRefError].defected(
                Defect.static_message("closed lane lost its driver defect")
            )
        )
    var first_program = Effect[
        Reading, AtomRefError, Application
    ]._leaf_with_storage[NoneType, step](context.graph.construction, None)
    var first_binding = context.bind(first_program^)
    __await first_binding
    var first_exit = first_binding.take_exit()
    var first: Reading
    try:
        first = first_exit^.take()
    except reason:
        return .failure(reason^)
    var source: AtomRef[Reading]
    try:
        source = body.source.try_clone()
    except error:
        return .failure(
            FailureReason[AtomRefError].expected(AtomRefError.memory(error))
        )
    var tracked = AtomProgram[
        PayloadView[Reading], AtomRefError, Application
    ].read[Reading](context.graph.construction, source^)
    var tracked_binding = context.bind(tracked^)
    __await tracked_binding
    var tracked_exit = tracked_binding.take_exit()
    var view: PayloadView[Reading]
    try:
        view = tracked_exit^.take()
    except reason:
        return .failure(reason^)
    var resource: ResourceBinding[
        SharedSlot[Atomic[Int]],
        Reading,
        AtomRefError,
        Application,
        Release,
        release,
    ]
    try:
        var acquisition = Effect[
            Reading, AtomRefError, Application
        ]._leaf_with_storage[NoneType, step](context.graph.construction, None)
        var memory = context.graph.construction.memory().try_clone()
        resource = ResourceBinding[
            SharedSlot[Atomic[Int]],
            Reading,
            AtomRefError,
            Application,
            Release,
            release,
        ].new(acquisition^, body.releases.try_clone(), memory)
    except error:
        return .failure(
            FailureReason[AtomRefError].expected(AtomRefError.memory(error))
        )
    var acquired_binding = context.bind(resource^)
    __await acquired_binding
    var acquired_exit = acquired_binding.take_exit()
    var acquired: ResourceValue[Reading]
    try:
        acquired = acquired_exit^.take()
    except reason:
        return .failure(reason^)
    var cooperation = context.cooperate()
    __await cooperation
    var yielded = cooperation.take_exit()
    try:
        _ = yielded^.take()
    except reason:
        return .failure(reason^)
    var selected = acquired.with_value(
        lambda (value: Reading) -> Int: value.number
    ).or_else(-1)
    return .success(Reading(first.number + selected + view.value().number))


def main() raises:
    comptime assert not conforms_to(Application, Copyable)
    var memory = prepare_frames(4096)
    var registry = AtomRegistry.new(
        BoundedQueueCapacity(8), PubSubOverflow.drop_oldest, memory
    )
    var source_id = id(memory, 17)
    var owner, retained_id = registry.try_clone(), source_id.try_clone()
    var source: AtomRef[Reading]
    try:
        source = AtomRef[Reading].new(
            owner^,
            retained_id^,
            Reading(7),
            8,
            PubSubOverflow.drop_oldest,
            memory,
        )
    except error:
        raise Error("source preparation failed")
    var releases = memory.reserve[Atomic[Int]]().initialize(Atomic(0)).share()
    var construction = EffectConstruction[AtomRefError, Application](
        memory.try_clone(), capacity
    )
    var plan = MemoryPlan(16 * 1024 * 1024)
    var cleanup_frames = prepare_frames(64)
    var cleanup = PreparedCleanupConfig[AtomRefError].new(
        PreparedCleanupPool[AtomRefError].prepare(plan, 16, 16),
        cleanup_frames.try_clone(),
    )
    var scopes = PreparedScopePool[AtomRefError].prepare(
        plan, 2, PreparedScopeLimits(4, 1), memory
    )
    scopes = scopes^.with_cleanup(cleanup^)
    var execution = PreparedScopedExecution[AtomRefError].try_new(
        scopes, RunFrames(memory.try_clone(), cleanup_frames^)
    )
    var program = AtomProgram[Reading, AtomRefError, Application].from_body(
        construction, execution, Body(source^, releases.try_clone())
    )
    var tracking = AtomReadContext.new(registry.try_clone(), memory)
    var retained_tracking = tracking.try_clone()
    var env = Application(memory.try_clone(), 0)
    var outcome = program.evaluate(tracking^)._unsafe_run_exit(env)
    var result: Reading
    try:
        result = outcome^.take()
    except reason:
        raise Error("native body failed")
    assert_equal(result.number, 10)
    assert_equal(env.steps, 2)
    assert_equal(releases.value().load(), 1)
    var dependencies = retained_tracking.collected()
    assert_equal(len(dependencies), 1)
    assert_true(dependencies.as_span()[0].id.equals(source_id))
    assert_equal(dependencies.as_span()[0].version, UInt64(1))
    var next_tracking = AtomReadContext.new(registry.try_clone(), memory)
    var retained_next = next_tracking.try_clone()
    var second_outcome = program.evaluate(next_tracking^)._unsafe_run_exit(env)
    var second: Reading
    try:
        second = second_outcome^.take()
    except reason:
        raise Error("reused native body failed")
    assert_equal(second.number, 14)
    assert_equal(env.steps, 4)
    assert_equal(releases.value().load(), 2)
    var next_dependencies = retained_next.collected()
    assert_equal(len(next_dependencies), 1)
    assert_true(next_dependencies.as_span()[0].id.equals(source_id))
    assert_equal(next_dependencies.as_span()[0].version, UInt64(1))
    assert_equal(len(dependencies), 1)
    var second_collect_refused = False
    try:
        _ = retained_tracking.collected()
    except error:
        second_collect_refused = error.code == MemoryError.NoSlot
    assert_true(second_collect_refused)
    var mapped_construction = EffectConstruction[Mapped, Application](
        memory.try_clone(), mapped_capacity
    )
    var mapped_cleanup_frames = prepare_frames(64)
    var mapped_cleanup = PreparedCleanupConfig[Mapped].new(
        PreparedCleanupPool[Mapped].prepare(plan, 4, 16), mapped_cleanup_frames^
    )
    var mapped_program = program^.map_error[Mapped](
        mapped_construction, mapped_cleanup, map_error
    )
    var mapped_outcome = mapped_program.evaluate(
        AtomReadContext.new(registry.try_clone(), memory)
    )._unsafe_run_exit(env)
    var mapped_result: Reading
    try:
        mapped_result = mapped_outcome^.take()
    except reason:
        raise Error("mapped native body failed")
    assert_equal(mapped_result.number, 18)
    assert_equal(env.steps, 6)
    assert_equal(releases.value().load(), 3)
    assert_mapped_channel(
        .failure(
            FailureReason[AtomRefError].expected(
                AtomRefError.foreign_registry()
            )
        ),
        AtomRefError.ForeignRegistry,
        construction,
        mapped_construction,
        mapped_cleanup,
        registry,
        memory,
        env,
    )
    assert_mapped_channel(
        .failure(
            FailureReason[AtomRefError].defected(
                Defect(771, "retained native defect")
            )
        ),
        -1,
        construction,
        mapped_construction,
        mapped_cleanup,
        registry,
        memory,
        env,
    )
    assert_mapped_channel(
        .failure(FailureReason[AtomRefError].interrupted()),
        0,
        construction,
        mapped_construction,
        mapped_cleanup,
        registry,
        memory,
        env,
    )


from effect.memory.layout import MemoryLayout
from effect.runtime.native_future import (
    _NativeOperation,
    _native_borrowed_transform,
    _native_exit,
)
from effect.reactivity.atom_native.program import _AtomFutureFactory, _BodyRun
from effect.scope.scoped import _ScopedRun
from effect.scope.resource import _UseResource
from effect.scope.layout import (
    scope_execution_layout,
    effect_acquisition_execution_layout,
)
from effect.reactivity.atom_ref.reads import _Tracked
from effect.reactivity.atom_ref.mutation import _Release
from effect.concurrent.semaphore import PreparedSemaphorePermit


def native_frame_layout() -> MemoryLayout:
    """Compiler layouts for this body's actual native, bind and scope roles."""
    comptime Factory = _AtomFutureFactory[Body]
    comptime Transform = _native_borrowed_transform[
        NoneType,
        Exit[Reading, AtomRefError],
        Reading,
        AtomRefError,
        _native_exit[Reading, AtomRefError],
    ]
    comptime Native = _NativeOperation[
        Factory, NoneType, Reading, AtomRefError, Transform
    ]
    var layout = Native.execution_layout()
    layout = layout.maximum(Factory.graph_binding_layout[Reading]())
    layout = layout.maximum(
        Factory.graph_binding_layout[PayloadView[Reading]]()
    )
    layout = layout.maximum(
        Factory.graph_binding_layout[ResourceValue[Reading]]()
    )
    layout = layout.maximum(
        Factory.graph_binding_layout[
            Binding[NoneType, AtomRefError, Application]
        ]()
    )
    layout = layout.maximum(scope_execution_layout[AtomRefError]())
    layout = layout.maximum(
        Effect[Reading, AtomRefError, Application].pending_execution_layout[
            _ScopedRun[_BodyRun[Body], Reading, AtomRefError, Application]
        ]()
    )
    layout = layout.maximum(
        Effect[
            PayloadView[Reading], AtomRefError, Application
        ].pending_execution_layout[
            _ScopedRun[
                _UseResource[
                    NoneType,
                    PreparedSemaphorePermit,
                    AtomRefError,
                    Application,
                    _Release,
                    _Tracked[Reading],
                    PayloadView[Reading],
                ],
                PayloadView[Reading],
                AtomRefError,
                Application,
            ]
        ]()
    )
    return layout.maximum(
        effect_acquisition_execution_layout[
            SharedSlot[Atomic[Int]],
            Reading,
            AtomRefError,
            Application,
            Release,
            release,
        ]()
    )


def prepare_frames(slots: Int) raises MemoryError -> PreparedMemory:
    var layout = native_frame_layout()
    return PreparedMemory(slots, layout.size(), max(64, layout.alignment()))
