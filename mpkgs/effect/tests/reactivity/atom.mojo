"""Derived Atom constructor, cold refresh, read, repeat and owned disposal."""
from std.testing import assert_equal, assert_true
from std.collections import Array
from effect.reactivity.atom.runtime import Atom, publication_memory
from effect.reactivity.atom.errors import AtomError
from effect.reactivity.atom_ref.context import AtomReadContext
from effect.reactivity.registry.runtime import AtomRegistry
from effect.reactivity.registry.identity import AtomId
from effect.reactivity.async_result import AsyncResult, AsyncResultPhase
from effect.data.primary_key import (
    KeyDomain,
    KeyNamespace,
    KeySegment,
    OwnedKeySegments,
    StableKey,
)
from effect.core.computation import (
    Effect,
    EffectConstruction,
    HasMemory,
    _GraphState,
)
from effect.core.outcome import Outcome
from effect.core.capture import UnsafeAuditedCapture
from effect.memory.storage import PreparedMemory, MemoryError, SharedSlot
from effect.runtime.poll import RunContext
from effect.concurrent.queue import BoundedQueueCapacity
from effect.concurrent.pub_sub import (
    PubSubOverflow,
    PubSubShutdown,
    PubSubError,
    PayloadView,
)
from std.atomic import Atomic


struct Domain(KeyDomain):
    comptime TAG = "atom"


@fieldwise_init
struct Value(Movable):
    var number: Int


@fieldwise_init
struct ErrorValue(Movable):
    var number: Int


@fieldwise_init
struct Environment(HasMemory):
    var frames: PreparedMemory
    var calls: SharedSlot[Atomic[Int]]

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames


def id(memory: PreparedMemory, number: UInt64) raises -> AtomId:
    var bytes: Array[UInt8, 1] = [97]
    var namespace = KeyNamespace[Domain](Span(bytes).as_imm(), memory)
    return AtomId.from_stable(
        StableKey[Domain].new(
            namespace,
            OwnedKeySegments[1]([KeySegment.unsigned(number)]),
            memory,
        )
    )


def error_memory(error: MemoryError) -> ErrorValue:
    return ErrorValue(error.code)


def evaluate(
    unused: NoneType, mut env: Environment
) -> Outcome[Value, ErrorValue]:
    return .success(Value(env.calls._unsafe_mut_pointer()[].fetch_add(1) + 1))


@fieldwise_init
struct Evaluator(
    Movable,
    UnsafeAuditedCapture,
    def(var AtomReadContext) -> Effect[Value, ErrorValue, Environment],
):
    var memory: PreparedMemory

    @staticmethod
    def audit_capture():
        pass

    def __call__(
        self, var context: AtomReadContext
    ) -> Effect[Value, ErrorValue, Environment]:
        try:
            var memory = self.memory.try_clone()
            return .leaf[NoneType, evaluate, error_memory](None, memory)
        except error:
            return .refused(error^, error_memory)


def run[
    A: Movable & Deinitable, E: Movable & Deinitable
](var program: Effect[A, E, Environment], mut env: Environment) raises -> A:
    var state = _GraphState[A, E, Environment]()
    var context = RunContext()
    while True:
        var result = state._unsafe_poll(program, env, context)
        if result:
            var terminal = result.take()
            try:
                return terminal^.take()
            except:
                raise Error("unexpected Atom fixture failure")


def main() raises:
    comptime assert not conforms_to(Value, Copyable)
    comptime assert not conforms_to(ErrorValue, Copyable)
    var memory = PreparedMemory(2048, 32768)
    var calls = memory.reserve[Atomic[Int]]().initialize(Atomic(0)).share()
    var env = Environment(memory.try_clone(), calls.try_clone())
    var registry = AtomRegistry.new(
        BoundedQueueCapacity(8), PubSubOverflow.drop_oldest, memory
    )
    var graph = registry.try_clone()
    var identity = id(memory, 1)
    var evaluator = Evaluator(memory.try_clone())
    var atom: Atom[Value, ErrorValue, Environment]
    try:
        atom = Atom[Value, ErrorValue, Environment].new(
            graph^, identity^, 4, PubSubOverflow.drop_oldest, evaluator^, memory
        )
    except:
        raise Error("Atom constructor refused")
    var selected = atom.construction(memory)
    var source = atom.as_source(selected)
    var initial = run(source.read(), env)
    assert_true(initial.value().phase() == AsyncResultPhase.Initial)
    _ = initial^
    initial_stream(atom, memory, env)
    var refresh = atom.refresh(memory)
    assert_equal(calls._unsafe_mut_pointer()[].load(), 0)
    _ = run(refresh^, env)
    var first = run(atom.read(memory), env)
    assert_true(Bool(first.value().current_success()))
    _ = first^
    _ = run(atom.refresh(memory), env)
    assert_equal(calls._unsafe_mut_pointer()[].load(), 2)
    _ = run(atom.dispose(PubSubShutdown.discard, memory), env)
    var prepared = prepared_atom(registry, memory)
    _ = run(prepared.refresh(memory), env)
    _ = run(prepared.dispose(PubSubShutdown.discard, memory), env)


from effect.reactivity.atom.memory import AtomMemory
from effect.concurrent.subscription_ref import SubscriptionRefMemory
from effect.concurrent.semaphore import (
    SemaphoreMemory,
    PositiveWeight,
    _State as SemaphoreState,
)
from effect.memory.storage import MemoryPlan, Partition
from effect.memory.frames import RunFrames
from effect.memory.cleanup import PreparedCleanupPool, PreparedCleanupConfig
from effect.scope.prepared import PreparedScopePool, PreparedScopeLimits
from effect.scope.execution import PreparedScopedExecution
from std.sys import size_of, align_of


struct PermitRows:
    pass


def prepared_atom(
    registry: AtomRegistry, memory: PreparedMemory
) raises -> Atom[Value, ErrorValue, Environment]:
    var plan = MemoryPlan(8 * 1024 * 1024)
    var rows = plan.partition(
        Partition[PermitRows](
            1, size_of[SemaphoreState](), max(64, align_of[SemaphoreState]())
        )
    )
    var permits: SemaphoreMemory
    try:
        permits = SemaphoreMemory.prepare(
            rows^, memory, PositiveWeight(1), 8, memory
        )
    except:
        raise Error("semaphore memory")
    var publication_cleanup = PreparedCleanupConfig[PubSubError].new(
        PreparedCleanupPool[PubSubError].prepare(plan, 8, 16),
        memory.try_clone(),
    )
    var status = SubscriptionRefMemory[
        AsyncResult[Value, AtomError[ErrorValue]]
    ](
        BoundedQueueCapacity(8),
        PubSubOverflow.drop_oldest,
        memory.try_clone(),
        memory.try_clone(),
        memory.try_clone(),
        memory.try_clone(),
        memory.try_clone(),
        memory.try_clone(),
        memory.try_clone(),
        publication_cleanup^,
    )
    var cleanup_frames = PreparedMemory(128, 32768)
    var cleanup = PreparedCleanupConfig[AtomError[ErrorValue]].new(
        PreparedCleanupPool[AtomError[ErrorValue]].prepare(plan, 8, 16),
        cleanup_frames.try_clone(),
    )
    var scopes = PreparedScopePool[AtomError[ErrorValue]].prepare(
        plan, 2, PreparedScopeLimits(4, 1), memory
    )
    scopes = scopes^.with_cleanup(cleanup^)
    var frames = RunFrames(memory.try_clone(), cleanup_frames^)
    var execution = PreparedScopedExecution[AtomError[ErrorValue]].try_new(
        scopes, frames
    )
    var storage = AtomMemory[Value, ErrorValue, Environment].new(
        status, permits, memory, memory, memory, 0, execution
    )
    var graph = registry.try_clone()
    var identity = id(memory, 2)
    var evaluator = Evaluator(memory.try_clone())
    try:
        return Atom[Value, ErrorValue, Environment].new_with_memory(
            graph^, identity^, evaluator^, storage
        )
    except:
        raise Error("prepared Atom constructor")


from effect.scope.shared import SharedScope
from effect.stream.cold import StreamReader
from effect.stream import Chunk


def initial_stream(
    atom: Atom[Value, ErrorValue, Environment],
    memory: PreparedMemory,
    mut env: Environment,
) raises:
    var source = atom.as_source(atom.construction(memory))
    var construction = EffectConstruction[PubSubError, Environment](
        memory.try_clone(), publication_memory
    )
    var plan = MemoryPlan(1 << 20)
    var cleanup = PreparedCleanupConfig[PubSubError].new(
        PreparedCleanupPool[PubSubError].prepare(plan, 4, 4), memory.try_clone()
    )
    var scope = SharedScope[PubSubError].prepare(memory, 4)
    var stream = source.changes(construction, cleanup)
    var reader = run(stream.open(scope), env)
    var initial = run(reader.pull(), env)
    var status = initial.take_next()
    assert_true(status.take().value().phase() == AsyncResultPhase.Initial)
    var closing = memory.try_clone()
    _ = run(scope.close[Environment, publication_memory](closing), env)
