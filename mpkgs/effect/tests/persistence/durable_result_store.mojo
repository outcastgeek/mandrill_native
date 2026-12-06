"""External-provider capability fixture; not a disk-durability qualification."""
from std.testing import assert_equal, assert_true
from std.atomic import Atomic
from effect.persistence.store import (
    DurableKeyValueStore,
    ConditionalKeyValueStore,
    HasDurableKeyValueStore,
)
from effect.persistence.durable_result_store import (
    read_durable,
    read_many_durable,
    write_durable,
    remove_durable,
    compare_exchange_durable,
)
from effect.persistence.persistable import Persistable
from effect.persistence.version import RecordVersion
from effect.persistence.result_store import StoredLookup
from effect.persistence.types import (
    StoreRequest,
    StoreResponse,
    StoreRead,
    StoreRevision,
    CompareExchangeRequest,
    CompareExchange,
    PersistenceError,
    BatchReadItem,
)
from effect.persistence.keys import copy_store_bytes
from effect.core.computation import HasMemory, EffectConstruction, Effect
from effect.core.outcome import Outcome, FailureReason
from effect.runtime.poll import PendingOperation, RunContext
from effect.memory.storage import PreparedMemory, MemoryError, SharedSlot
from effect.memory.buffer import PreparedValues
from effect.schema.context import ParseLimits
from effect.schema.issue import SchemaIssue
from effect.schema.variants.outcome_values import StoredOutcome
from effect.data.primary_key import KeyNamespace
from effect.time.duration import UtcMillis
from persistable import Value, codec, Segments, Domain


@fieldwise_init
struct Backend(Movable):
    var code: Int


@fieldwise_init
struct Operation(PendingOperation):
    comptime A = StoreResponse[Backend]
    comptime E = FailureReason[Backend]
    var count: SharedSlot[Atomic[Int]]
    var request: Optional[StoreRequest]
    var conditional: Bool
    var memory: PreparedMemory

    def request_interrupt(mut self):
        pass

    def cancelled(self) -> Self.E:
        return .interrupted()

    def driver_lost(self) -> Self.E:
        return .interrupted()

    def settle_driver_loss(mut self) -> Self.E:
        return .interrupted()

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        _ = self.count._unsafe_mut_pointer()[].fetch_add(1)
        if self.conditional:
            return Outcome[Self.A, Self.E].success(
                Self.A(
                    Self.A.Conditional,
                    conditional=CompareExchange.conflict(None),
                )
            )
        var request = self.request.take()
        if request.command == StoreRequest.Get:
            return Outcome[Self.A, Self.E].success(
                Self.A(Self.A.Read, StoreRead.missing())
            )
        if request.command == StoreRequest.Put:
            var revision: StoreRevision
            try:
                revision = StoreRevision(1)
            except:
                return Outcome[Self.A, Self.E].failure(.expected(Backend(1)))
            return Outcome[Self.A, Self.E].success(
                Self.A(Self.A.Written, revision=revision)
            )
        if request.command == StoreRequest.Remove:
            return Outcome[Self.A, Self.E].success(Self.A(Self.A.Removed))
        var batch: PreparedValues[BatchReadItem[Backend]]
        try:
            batch = PreparedValues[BatchReadItem[Backend]](
                self.memory, len(request.keys.value())
            )
            for index in range(len(request.keys.value())):
                batch.append(
                    BatchReadItem[Backend](
                        request.keys.value()._unsafe_at(index).try_clone(),
                        .success(StoreRead.missing()),
                    )
                )
        except:
            return Outcome[Self.A, Self.E].failure(.expected(Backend(2)))
        return Outcome[Self.A, Self.E].success(
            Self.A(Self.A.Batch, batch=batch^)
        )


@fieldwise_init
struct External(ConditionalKeyValueStore, DurableKeyValueStore):
    comptime Error = Backend
    comptime Operation = Operation
    var count: SharedSlot[Atomic[Int]]
    var memory: PreparedMemory

    def start(self, var request: StoreRequest) raises MemoryError -> Operation:
        return Operation(
            self.count.try_clone(), request^, False, self.memory.try_clone()
        )

    def start_compare_exchange(
        self, var request: CompareExchangeRequest
    ) raises MemoryError -> Operation:
        return Operation(
            self.count.try_clone(), None, True, self.memory.try_clone()
        )


@fieldwise_init
struct Environment(HasDurableKeyValueStore, HasMemory):
    comptime DurableStore = External
    var memory_owner: PreparedMemory
    var external: External

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.memory_owner

    def durable_key_value_store(ref self) -> ref[self] External:
        return self.external


@fieldwise_init
struct Input(Movable, def() -> Value[0]):
    def __call__(self) -> Value[0]:
        return Value[0](7)


@fieldwise_init
struct Inputs(Movable, def() raises MemoryError -> PreparedValues[Value[0]]):
    var memory: PreparedMemory

    def __call__(self) raises MemoryError -> PreparedValues[Value[0]]:
        var inputs = PreparedValues[Value[0]](self.memory, 1)
        inputs.append(Value[0](7))
        return inputs^


@fieldwise_init
struct Terminal(Movable, def() -> StoredOutcome[Value[1], Value[2]]):
    def __call__(self) -> StoredOutcome[Value[1], Value[2]]:
        return .success(Value[1](11))


def capacity(error: MemoryError) -> PersistenceError[Backend]:
    return .codec(SchemaIssue.backing(error))


def evaluate[
    A: Movable & Deinitable
](
    var program: Effect[A, PersistenceError[Backend], Environment],
    mut env: Environment,
) raises -> A:
    var result = program._unsafe_run_exit(env)
    try:
        return result^.take()
    except:
        raise Error("durable operation")


def main() raises:
    var memory = PreparedMemory(4096, 65536)
    var count = memory.reserve[Atomic[Int]]().initialize(Atomic(0)).share()
    var env = Environment(
        memory.try_clone(), External(count.try_clone(), memory.try_clone())
    )
    var construction = EffectConstruction[
        PersistenceError[Backend], Environment
    ](memory.try_clone(), capacity)
    var version: RecordVersion
    try:
        version = RecordVersion.new("v1", memory)
    except:
        raise Error("version")
    var record: Persistable[Value[0], Value[1], Value[2], Domain]
    try:
        record = Persistable[Value[0], Value[1], Value[2], Domain].new(
            KeyNamespace[Domain]("durable", memory),
            version^,
            Segments(memory.try_clone()),
            codec[1](memory),
            codec[2](memory),
            ParseLimits(65536, 32, 1024, 4096, 1024),
            memory,
        )
    except:
        raise Error("record")
    var cold = read_durable[Environment](
        construction, record, Input(), UtcMillis(0)
    )
    assert_equal(count.value().load(), 0)
    assert_true(evaluate(cold^, env).is_missing())
    var written = evaluate(
        write_durable[Environment](
            construction, record, Input(), Terminal(), None
        ),
        env,
    )
    assert_equal(written.value(), UInt64(1))
    assert_true(
        not evaluate(
            remove_durable[Environment](construction, record, Input()), env
        )
    )
    var batch = evaluate(
        read_many_durable[Environment](
            construction, record, Inputs(memory.try_clone()), UtcMillis(0)
        ),
        env,
    )
    assert_equal(len(batch), 1)
    var input = Value[0](7)
    var key = record.key(input)
    var exchanged = evaluate(
        compare_exchange_durable[Environment](
            construction, copy_store_bytes(key.as_bytes(), memory), None, None
        ),
        env,
    )
    assert_true(not exchanged.written)
    assert_equal(count.value().load(), 5)
