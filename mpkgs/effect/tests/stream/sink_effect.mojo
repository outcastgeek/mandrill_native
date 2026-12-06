"""Cold sink factories, pending ordered steps, scoped errors and collection."""
from std.testing import assert_equal, assert_false, assert_true
from effect.core.computation import (
    Effect,
    EffectConstruction,
    Exit,
    HasMemory,
    _GraphState,
)
from effect.core.outcome import Outcome, FailureReason, PrimaryOutcome
from effect.memory.storage import (
    PreparedMemory,
    MemoryPlan,
    MemoryError,
    SlotLease,
    SharedSlot,
)
from effect.memory.buffer import PreparedValues
from effect.memory.cleanup import PreparedCleanupConfig, PreparedCleanupPool
from effect.memory.frames import RunFrames
from effect.runtime.poll import RunContext, PendingOperation
from effect.scope.execution import PreparedScopedExecution
from effect.scope.prepared import PreparedScopePool, PreparedScopeLimits
from effect.scope.shared import SharedScope
from effect.stream.cold import Chunk, EffectStreamReader, Stream, StreamReader
from effect.stream.sinks.core import Sink
from effect.stream.sinks.consumers import fold_sink, collect_sink, for_each_sink


@fieldwise_init
struct Domain(Movable):
    var code: Int
    var owner: Optional[SlotLease[Int]]


@fieldwise_init
struct Item(Movable):
    var owner: SlotLease[Int]

    def into_owner(deinit self) -> SlotLease[Int]:
        return self.owner^


@fieldwise_init
struct State(Movable):
    var total: Int
    var owner: Optional[SlotLease[Int]]


@fieldwise_init
struct Env(HasMemory):
    var memory_owner: PreparedMemory

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.memory_owner


@fieldwise_init
struct Facts(Movable):
    var opens: Int
    var steps: Int
    var order: Int
    var initials: Int
    var consumed: Int


@fieldwise_init
struct Settings(Movable):
    var facts: SharedSlot[Facts]
    var fail_close: Bool


@fieldwise_init
struct Cursor(EffectStreamReader):
    comptime Item = Item
    comptime Error = Domain
    comptime Environment = Env
    var index: SharedSlot[Int]
    var fail_close: Bool

    @staticmethod
    def pull(
        index: SharedSlot[Int], mut env: Env
    ) -> Outcome[Chunk[Item], Domain]:
        var cursor = index._unsafe_mut_pointer()
        var next = cursor[]
        cursor[] += 1
        if next == 0:
            return .success(Chunk[Item].values(PreparedValues[Item].empty()))
        if next > 2:
            return .success(Chunk[Item].end())
        try:
            return .success(
                Chunk[Item].one(
                    Item(env.memory().reserve[Int]().initialize(next))
                )
            )
        except error:
            return .failure(refuse(error))

    @staticmethod
    def finish(fail: Bool, mut env: Env) -> Outcome[NoneType, Domain]:
        if fail:
            return .failure(Domain(19, None))
        return .success(None)

    def read(
        self, storage: EffectConstruction[Domain, Env]
    ) -> Effect[Chunk[Item], Domain, Env]:
        try:
            return Effect[Chunk[Item], Domain, Env]._leaf_with_storage[
                SharedSlot[Int], Self.pull
            ](storage, self.index.try_clone())
        except error:
            return .construction_refused(storage, error^)

    def close(
        self, storage: EffectConstruction[Domain, Env]
    ) -> Effect[NoneType, Domain, Env]:
        return Effect[NoneType, Domain, Env]._leaf_with_storage[
            Bool, Self.finish
        ](storage, self.fail_close)


def refuse(error: MemoryError) -> Domain:
    return Domain(error.code, None)


def open_cursor(settings: Settings, mut env: Env) -> Outcome[Cursor, Domain]:
    settings.facts._unsafe_mut_pointer()[].opens += 1
    try:
        return .success(
            Cursor(
                env.memory().reserve[Int]().initialize(0).share(),
                settings.fail_close,
            )
        )
    except error:
        return .failure(refuse(error))


def make(
    settings: Settings,
    var scope: SharedScope[Domain],
    storage: EffectConstruction[Domain, Env],
) -> Effect[Cursor, Domain, Env]:
    var fail_close = settings.fail_close

    def cleanup(
        primary: PrimaryOutcome[Domain],
    ) raises FailureReason[Domain] {var fail_close}:
        if fail_close:
            raise FailureReason[Domain].expected(Domain(19, None))

    try:
        scope.add_finalizer(storage.memory(), cleanup)
    except reason:
        return Effect[Cursor, Domain, Env].from_exit_once_with_storage(
            storage, Exit[Cursor, Domain].failure(reason^)
        )
    try:
        return Effect[Cursor, Domain, Env]._leaf_with_storage[
            Settings, open_cursor
        ](storage, Settings(settings.facts.try_clone(), settings.fail_close))
    except error:
        return .construction_refused(storage, error^)


@fieldwise_init
struct Context(Movable):
    var memory: PreparedMemory
    var facts: SharedSlot[Facts]
    var fail_step: Bool
    var token: SlotLease[Int]


def initial(context: Context) -> State:
    context.facts._unsafe_mut_pointer()[].initials += 1
    try:
        return State(
            0, context.memory.reserve[Int]().initialize(context.token.value())
        )
    except:
        return State(0, None)


@fieldwise_init
struct Call(Movable):
    var state: Optional[State]
    var item: Optional[Item]
    var facts: SharedSlot[Facts]
    var fail: Bool


@fieldwise_init
struct Step(PendingOperation):
    comptime A = State
    comptime E = FailureReason[Domain]
    var call: Optional[SharedSlot[Call]]
    var pending: Bool

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[State, FailureReason[Domain]]]:
        if self.pending:
            self.pending = False
            return None
        guard case .some(ref selected) = self.call else:
            return Outcome[State, FailureReason[Domain]].failure(
                FailureReason[Domain].expected(Domain(-1, None))
            )
        var call = selected._unsafe_mut_pointer()
        var state = call[].state.take()
        var item = call[].item.take()
        var number = item.owner.value()
        call[].facts._unsafe_mut_pointer()[].steps += 1
        call[].facts._unsafe_mut_pointer()[].order = (
            call[].facts.value().order * 10 + number
        )
        if call[].fail and number == 2:
            return Outcome[State, FailureReason[Domain]].failure(
                FailureReason[Domain].expected(Domain(7, item^.into_owner()))
            )
        state.total = state.total * 10 + number
        return Outcome[State, FailureReason[Domain]].success(state^)

    def cancelled(self) -> FailureReason[Domain]:
        return .interrupted()

    def driver_lost(self) -> FailureReason[Domain]:
        return .interrupted()


def start_step(call: SharedSlot[Call], mut env: Env) -> Step:
    try:
        return Step(call.try_clone(), True)
    except:
        return Step(None, False)


def step(
    context: Context,
    var state: State,
    var item: Item,
    storage: EffectConstruction[Domain, Env],
) -> Effect[State, Domain, Env]:
    try:
        var call = (
            context.memory.reserve[Call]()
            .initialize(
                Call(
                    state^, item^, context.facts.try_clone(), context.fail_step
                )
            )
            .share()
        )
        var memory = storage.memory().try_clone()
        return Effect[State, Domain, Env].pending_reason[
            SharedSlot[Call], Step, start_step, refuse
        ](call^, memory)
    except error:
        return .construction_refused(storage, error^)


@fieldwise_init
struct ConsumeCall(Movable):
    var item: Item
    var facts: SharedSlot[Facts]


def consume(
    context: Context, var item: Item, storage: EffectConstruction[Domain, Env]
) -> Effect[NoneType, Domain, Env]:
    try:
        return Effect[NoneType, Domain, Env]._leaf_with_storage[
            ConsumeCall, consume_now
        ](storage, ConsumeCall(item^, context.facts.try_clone()))
    except error:
        return .construction_refused(storage, error^)


def consume_now(call: ConsumeCall, mut env: Env) -> Outcome[NoneType, Domain]:
    _ = call.item.owner.value()
    call.facts._unsafe_mut_pointer()[].consumed += 1
    return .success(None)


@fieldwise_init
struct Custom(Movable):
    var storage: EffectConstruction[Domain, Env]
    var token: SlotLease[Int]


def first(
    custom: Custom, var reader: StreamReader[Item, Domain, Env]
) -> Effect[Chunk[Item], Domain, Env]:
    _ = custom.token.value()
    return reader.pull()


def run[
    A: Movable & Deinitable
](recipe: Effect[A, Domain, Env], mut env: Env) -> Outcome[
    A, FailureReason[Domain]
]:
    var state = _GraphState[A, Domain, Env]()
    var context = RunContext()
    while True:
        if case .some(var result) = state._unsafe_poll(recipe, env, context):
            return result^


def success[
    A: Movable & Deinitable
](var value: Outcome[A, FailureReason[Domain]]) raises -> A:
    try:
        return value^.take()
    except:
        raise Error("expected sink success")


def expected[
    A: Movable & Deinitable
](var value: Outcome[A, FailureReason[Domain]]) raises -> Int:
    try:
        _ = value^.take()
    except reason:
        try:
            return reason^.take_expected().code
        except:
            raise Error("expected typed sink error")
    raise Error("unexpected sink success")


def compound[
    A: Movable & Deinitable
](var value: Outcome[A, FailureReason[Domain]]) raises -> Int:
    try:
        _ = value^.take()
    except reason:
        try:
            var report = reason^.take_finalization()
            return report.cleanups.count()
        except:
            raise Error("expected sink cleanup failure")
    raise Error("unexpected compound success")


def stream(
    facts: SharedSlot[Facts],
    close_failure: Bool,
    storage: EffectConstruction[Domain, Env],
) raises MemoryError -> Stream[Item, Domain, Env]:
    return Stream[Item, Domain, Env].from_effect_factory[
        Cursor, Settings, make
    ](Settings(facts.try_clone(), close_failure), storage)


def context(
    memory: PreparedMemory, facts: SharedSlot[Facts], fail: Bool
) raises MemoryError -> Context:
    return Context(
        memory.try_clone(),
        facts.try_clone(),
        fail,
        memory.reserve[Int]().initialize(0),
    )


def main() raises:
    comptime assert not conforms_to(Item, Copyable)
    comptime assert not conforms_to(State, Copyable)
    comptime assert not conforms_to(Domain, Copyable)
    comptime assert not conforms_to(Context, Copyable)
    var memory = PreparedMemory(512, 32768)
    var env = Env(memory.try_clone())
    var storage = EffectConstruction[Domain, Env](memory.try_clone(), refuse)
    var cleanup_frames = PreparedMemory(256, 32768)
    var cleanup_controls = PreparedMemory(64, 8192)
    var config = PreparedCleanupConfig[Domain].new(
        PreparedCleanupPool[Domain].prepare(MemoryPlan(1 << 20), 8, 4),
        cleanup_controls^,
    )
    var scopes = (
        PreparedScopePool[Domain]
        .prepare(MemoryPlan(1 << 20), 2, PreparedScopeLimits(4, 0), memory)
        .with_cleanup(config^)
    )
    var execution = PreparedScopedExecution[Domain](
        scopes^, RunFrames(memory.try_clone(), cleanup_frames^)
    )
    var facts = memory.reserve[Facts]().initialize(Facts(0, 0, 0, 0, 0)).share()
    var folded = fold_sink[Item, State, Domain, Env, Context, initial, step](
        context(memory, facts, False), storage
    )
    var program = folded.run(storage, execution, stream(facts, False, storage))
    assert_equal(facts.value().opens, 0)
    assert_equal(facts.value().steps, 0)
    assert_equal(facts.value().initials, 0)
    var first_state = success(run(program, env))
    assert_equal(first_state.total, 12)
    assert_equal(facts.value().order, 12)
    var second_state = success(run(program, env))
    assert_equal(second_state.total, 12)
    assert_equal(facts.value().opens, 2)
    assert_equal(facts.value().initials, 2)
    assert_equal(facts.value().order, 1212)

    var custom = Sink[Item, Chunk[Item], Domain, Env].new[Custom, first](
        Custom(storage.try_clone(), memory.reserve[Int]().initialize(9)),
        storage,
    )
    var empty = success(
        run(custom.run(storage, execution, stream(facts, False, storage)), env)
    )
    assert_equal(empty.__len__(), 0)
    assert_false(empty.is_end())
    var each = for_each_sink[Item, Domain, Env, Context, consume](
        context(memory, facts, False), storage
    )
    _ = success(
        run(each.run(storage, execution, stream(facts, False, storage)), env)
    )
    assert_equal(facts.value().consumed, 2)
    var failing = fold_sink[Item, State, Domain, Env, Context, initial, step](
        context(memory, facts, True), storage
    )
    assert_equal(
        expected(
            run(
                failing.run(storage, execution, stream(facts, False, storage)),
                env,
            )
        ),
        7,
    )
    assert_equal(
        compound(
            run(
                failing.run(storage, execution, stream(facts, True, storage)),
                env,
            )
        ),
        1,
    )

    var collect = collect_sink[Item, Domain, Env](None, storage)
    var all = success(
        run(collect.run(storage, execution, stream(facts, False, storage)), env)
    )
    assert_equal(len(all), 2)
    assert_true(all.capacity() >= 2)
    guard case .some(var item) = all.pop_front() else:
        raise Error("missing first collected item")
    assert_equal(item.owner.value(), 1)
    var bounded = collect_sink[Item, Domain, Env](1, storage)
    assert_true(
        run(
            bounded.run(storage, execution, stream(facts, False, storage)), env
        ).is_failure()
    )
