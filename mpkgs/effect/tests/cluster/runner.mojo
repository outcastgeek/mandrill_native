"""Real volatile acceptance, native scoped execution and fenced completion."""
from std.utils import Variant
from std.atomic import Atomic
from std.testing import assert_equal, assert_true
from max.gpu.host import DeviceContext
from effect.cluster.runner import (
    ClusterRunner,
    ClusterRunnerError,
    ClusterRunOutcome,
)
from effect.cluster.executor import ClusterExecutor, HasClusterExecutor
from effect.cluster.typed import (
    PreparedClusterStore,
    ClusterAddress,
    ClusterOwner,
    AcceptedRequest,
    ClaimOptions,
    activate,
    accept,
)
from effect.cluster.types import (
    ClusterError,
    HasClusterMessageStore,
    SavedReply,
    AcceptancePolicy,
    MessageDisposition,
    DurableClusterMessageStore,
)
from effect.cluster.identity import (
    ClusterEntityType,
    ClusterEntityId,
    ClusterShardId,
    ClusterRequestId,
    ClusterObserverId,
    ActivationId,
)
from effect.core.encoded import EncodedBytes
from effect.core.identity import IdentityTextError, _ErasedIdentity
from effect.memory.buffer import PreparedValues
from effect.core.computation import Effect, EffectConstruction
from effect.core.outcome import Outcome
from effect.data.primary_key import (
    KeyDomain,
    KeyNamespace,
    StableKey,
    PreparedKeyError,
)
from effect.rpc.wire import _freeze
from effect.memory.storage import (
    PreparedMemory,
    MemoryError,
    MemoryPlan,
    SharedSlot,
)
from effect.memory.frames import RunFrames
from effect.memory.cleanup import PreparedCleanupPool, PreparedCleanupConfig
from effect.runtime.max_cpu import MAXCPUProvider, HasMAXTaskProvider
from effect.runtime.shared_fork import HasTaskEnvironment
from effect.runtime.parallel import PositiveWidth, InvalidWidth
from effect.scope.prepared import PreparedScopePool, PreparedScopeLimits
from effect.scope.execution import PreparedScopedExecution
from effect.time.duration import (
    HasWallClock,
    TestWallClock,
    UtcMillis,
    TimeError,
)
from effect.time.schedule import Duration


struct Domain(KeyDomain):
    comptime TAG = "runner"


@fieldwise_init
struct ExecutionError(Movable):
    var code: Int


@fieldwise_init
struct Work(Movable):
    var payload: EncodedBytes
    var calls: SharedSlot[Atomic[Int]]

    def into_parts(deinit self) -> Tuple[EncodedBytes, SharedSlot[Atomic[Int]]]:
        return self.payload^, self.calls^


def execute(var work: Work) -> SavedReply[EncodedBytes]:
    var payload, owner = work^.into_parts()
    ref calls = owner._unsafe_mut_pointer()[]
    _ = calls.fetch_add(1)
    return SavedReply[EncodedBytes](0, payload^)


def execution_memory(error: MemoryError) -> ExecutionError:
    return ExecutionError(error.code)


@fieldwise_init
struct Executor(ClusterExecutor):
    comptime Environment = Env
    comptime Bytes = EncodedBytes
    comptime Error = ExecutionError
    var memory: PreparedMemory
    var calls: SharedSlot[Atomic[Int]]

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.memory.try_clone(), self.calls.try_clone())

    def execute(
        self, var address: ClusterAddress, var encoded_request: EncodedBytes
    ) -> Effect[SavedReply[EncodedBytes], ExecutionError, Env]:
        var construction: EffectConstruction[ExecutionError, Env]
        try:
            construction = EffectConstruction[ExecutionError, Env](
                self.memory.try_clone(), execution_memory
            )
        except error:
            return .refused(error^, execution_memory)
        try:
            return Effect[
                SavedReply[EncodedBytes], ExecutionError, Env
            ].sync_once_with_storage[Work, execute](
                construction, Work(encoded_request^, self.calls.try_clone())
            )
        except error:
            return .construction_refused(construction, error^)


@fieldwise_init
struct Env(
    HasClusterExecutor,
    HasClusterMessageStore,
    HasMAXTaskProvider,
    HasTaskEnvironment,
    HasWallClock,
):
    comptime task_width = 1
    comptime Store = PreparedClusterStore[EncodedBytes, 2, 1]
    comptime Executor = Executor
    comptime WallClockType = TestWallClock
    var frames: PreparedMemory
    var tasks: MAXCPUProvider[1]
    var store: Self.Store
    var executor: Self.Executor
    var clock: Self.WallClockType

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames

    def task_provider(ref self) -> ref[self] MAXCPUProvider[1]:
        return self.tasks

    def cluster_message_store(ref self) -> ref[self] Self.Store:
        return self.store

    def cluster_executor(ref self) -> ref[self] Self.Executor:
        return self.executor

    def wall_clock(ref self) -> ref[self] Self.WallClockType:
        return self.clock

    def task_environment(self) raises MemoryError -> Self:
        return Self(
            self.frames.try_clone(),
            self.tasks.try_clone(),
            self.store.try_clone(),
            self.executor.try_clone(),
            self.clock.try_clone(),
        )


comptime ErrorType = ClusterRunnerError[ClusterError, ExecutionError, TimeError]


def memory_error(error: MemoryError) -> ErrorType:
    return ErrorType.memory(error)


def scenario() raises Variant[
    Error,
    MemoryError,
    ClusterError,
    IdentityTextError,
    PreparedKeyError,
    TimeError,
    InvalidWidth,
]:
    var memory = PreparedMemory(2048, 65536)
    var callbacks = PreparedMemory(1024, 65536)
    var cleanup_frames = PreparedMemory(1024, 65536)
    var namespace = KeyNamespace[Domain]("cluster", memory)
    var key = StableKey[Domain].new(namespace, UInt64(1), memory)
    var request = ClusterRequestId.from_stable(key.try_clone())
    var observer = ClusterObserverId.from_stable(key.try_clone())
    var address = ClusterAddress(
        ClusterEntityType.from_bytes(_freeze("entity".as_bytes(), memory)),
        ClusterEntityId.from_stable(key.try_clone()),
        ClusterShardId.from_stable(key.try_clone()),
    )
    var calls = memory.reserve[Atomic[Int]]().initialize(Atomic[Int](0)).share()
    var store = Env.Store.prepare(memory, 512, 8192)
    var contexts: Array[DeviceContext.CPU, 1] = [DeviceContext.CPU(api="cpu")]
    var env = Env(
        memory.try_clone(),
        MAXCPUProvider[1](contexts^, memory),
        store.try_clone(),
        Executor(memory.try_clone(), calls.try_clone()),
        TestWallClock(memory, UtcMillis(2)),
    )
    var policy: AcceptancePolicy
    try:
        policy = AcceptancePolicy(
            Duration.from_milliseconds(100),
            Duration.from_milliseconds(100),
            UInt32(3),
            AcceptancePolicy.Reject,
        )
    except:
        raise Error("acceptance policy")
    var payload = _freeze("reply".as_bytes(), memory)
    var accepted = accept[Env, ClusterError.from_memory](
        AcceptedRequest[EncodedBytes](
            address.try_clone(),
            request.try_clone(),
            payload.try_clone(),
            None,
            UtcMillis(0),
            policy,
        ),
        memory,
    )._unsafe_run_exit(env)
    try:
        _ = accepted^.take()
    except:
        raise Error("acceptance failed")
    var activated = activate[Env, ClusterError.from_memory](
        address.try_clone(),
        ActivationId.from_stable(key^),
        UtcMillis(0),
        UtcMillis(100),
        memory,
    )._unsafe_run_exit(env)
    var owner: ClusterOwner
    try:
        owner = activated^.take().take_lease().take_owner()
    except:
        raise Error("activation failed")
    var construction = EffectConstruction[ErrorType, Env](
        memory.try_clone(), memory_error
    )
    var plan = MemoryPlan(16 * 1024 * 1024)
    var cleanup = PreparedCleanupConfig[ErrorType].new(
        PreparedCleanupPool[ErrorType].prepare(plan, 16, 8),
        cleanup_frames.try_clone(),
    )
    var scopes = PreparedScopePool[ErrorType].prepare(
        plan, 1, PreparedScopeLimits(4, 1), callbacks
    )
    scopes = scopes^.with_cleanup(cleanup^)
    var execution = PreparedScopedExecution[ErrorType].try_new(
        scopes, RunFrames(memory.try_clone(), cleanup_frames.try_clone())
    )
    var run = ClusterRunner.run_once[Env](
        construction,
        execution,
        ClaimOptions(owner^, UtcMillis(1), UtcMillis(50), 1),
        PositiveWidth(1),
    )
    assert_equal(calls.value().load(), 0)
    var completed = run._unsafe_run_exit(env)
    var output: PreparedValues[Outcome[ClusterRunOutcome, ErrorType]]
    try:
        output = completed^.take()
    except:
        raise Error("runner failed")
    assert_equal(len(output), 1)
    assert_true(output.as_span()[0].is_success())
    assert_equal(calls.value().load(), 1)
    var raw_address = address^._erase()
    var raw_request = _ErasedIdentity.from_stable[
        ClusterRequestId.RoleType, 24
    ](request^)
    var raw_observer = _ErasedIdentity.from_stable[
        ClusterObserverId.RoleType, 25
    ](observer^)
    var observed = store.observe_now(
        raw_address, raw_request, raw_observer, None
    )
    assert_equal(observed.disposition, MessageDisposition.Completed)
    assert_true(observed.reply.value().payload.equals(payload))
    comptime assert not conforms_to(
        Env.Store, DurableClusterMessageStore
    ), "volatile memory does not warrant restart durability"


def main() raises:
    try:
        scenario()
    except:
        raise Error("Cluster runner consumer")
