"""A recorded order workflow: reserve inventory, arrange delivery, replay the result.

Build this example without running it while the whole-plan execution gate is closed.
Domain rejection is Outcome.failure; activity/engine failures remain the body error.
"""
from std.builtin._coroutine import Coroutine
from effect.workflow.definition import WorkflowDefinition
from effect.workflow.activity_definition import WorkflowActivity
from effect.workflow.typed_activity import (
    TypedWorkflowActivity,
    ActivityRunError,
    ActivityAttempt,
)
from effect.workflow.execution import TypedWorkflowDefinition, WorkflowRunError
from effect.workflow.durable import Durable, DurableContext
from effect.workflow.durable_native import NativeDurableBodyFactory
from effect.workflow.typed import PreparedWorkflowEngine
from effect.workflow.types import HasWorkflowEngine, WorkflowError
from effect.workflow.identity import (
    WorkflowRunId,
    WorkflowActivityId,
    WorkflowDefinitionId,
    WorkflowVersion,
)
from effect.workflow.codec import immutable_bytes
from effect.core.computation import Effect, EffectConstruction, Exit
from effect.core.outcome import Outcome, FailureReason
from effect.core.encoded import EncodedBytes
from effect.runtime.native_context import FutureContext
from effect.memory.storage import (
    HasMemory,
    PreparedMemory,
    MemoryPlan,
    MemoryError,
    SharedSlot,
    Partition,
    RegionKey,
)
from effect.memory.cleanup import PreparedCleanupConfig, PreparedCleanupPool
from effect.memory.frames import RunFrames
from effect.scope.prepared import PreparedScopePool, PreparedScopeLimits
from effect.scope.execution import PreparedScopedExecution
from effect.schema.scalar import json_string
from effect.schema.strings import SchemaString
from effect.schema.context import ParseLimits
from effect.data.primary_key import KeyDomain, KeyNamespace, StableKey


struct Orders(KeyDomain):
    comptime TAG = "order-workflow"


struct CleanupFrames:
    pass


@fieldwise_init
struct ServiceFailure(Movable):
    var code: Int


@fieldwise_init
struct Application(HasMemory, HasWorkflowEngine):
    comptime Engine = PreparedWorkflowEngine[EncodedBytes, 2, 2, 8]
    var frames: PreparedMemory
    var engine: Self.Engine
    var service_calls: Int

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames

    def workflow_engine(ref self) -> ref[self] Self.Engine:
        return self.engine


def service_memory(error: MemoryError) -> ServiceFailure:
    return ServiceFailure(error.code)


comptime BodyError = ActivityRunError[WorkflowError, ServiceFailure]
comptime OrderOutcome = Outcome[SchemaString, SchemaString]


def invoke(
    delivery: Bool, mut env: Application
) -> Outcome[OrderOutcome, ServiceFailure]:
    env.service_calls += 1
    try:
        var receipt = SchemaString.from_text(
            "delivery-booked" if delivery else "inventory-reserved",
            env.memory(),
        )
        return .success(OrderOutcome.success(receipt^))
    except error:
        return .failure(ServiceFailure(error.code))


@fieldwise_init
struct Service(
    Movable,
    def(
        SharedSlot[SchemaString],
    ) -> Effect[OrderOutcome, ServiceFailure, Application],
):
    var frames: PreparedMemory
    var delivery: Bool

    def __call__(
        self, input: SharedSlot[SchemaString]
    ) -> Effect[OrderOutcome, ServiceFailure, Application]:
        if input.value().as_str().byte_length() == 0:
            try:
                var reason = SchemaString.from_text("empty-order", self.frames)
                return .from_result_once_with_storage(
                    EffectConstruction[ServiceFailure, Application](
                        self.frames.try_clone(), service_memory
                    ),
                    .success(OrderOutcome.failure(reason^)),
                )
            except error:
                return .refused(error^, service_memory)
        try:
            var frames = self.frames.try_clone()
            return Effect[OrderOutcome, ServiceFailure, Application].leaf[
                Bool, invoke, service_memory
            ](self.delivery, frames)
        except error:
            return .refused(error^, service_memory)


comptime Activity = TypedWorkflowActivity[
    SchemaString,
    SchemaString,
    SchemaString,
    ServiceFailure,
    Application,
    Service,
]


@fieldwise_init
struct OrderPlan(Movable):
    var reserve: Activity
    var delivery: Activity
    var run: WorkflowRunId
    var construction: EffectConstruction[BodyError, Application]
    var execution: PreparedScopedExecution[BodyError]


@fieldwise_init
struct OrderArgs(Movable):
    var reserve: Activity
    var delivery: Activity
    var run: WorkflowRunId
    var input: SchemaString

    def into_parts(
        deinit self,
    ) -> Tuple[Activity, Activity, WorkflowRunId, SchemaString]:
        return (self.reserve^, self.delivery^, self.run^, self.input^)


@fieldwise_init
struct OrderBody(NativeDurableBodyFactory):
    comptime Value = OrderOutcome
    comptime Error = BodyError
    comptime Environment = Application
    var args: SharedSlot[Optional[OrderArgs]]

    def make(
        ref self,
        ref context: DurableContext[BodyError, Application],
        mut native: FutureContext,
    ) raises MemoryError -> Coroutine[
        Exit[OrderOutcome, BodyError],
        origin_of(self, context, native)._mlir_origin,
    ]:
        return order(self, context, native)


__async def order(
    ref body: OrderBody,
    ref context: DurableContext[BodyError, Application],
    mut native: FutureContext,
) -> Exit[OrderOutcome, BodyError]:
    var slot = body.args._unsafe_mut_pointer()[].take()
    var reserve, delivery, run, input = slot^.into_parts()
    var first: Durable[OrderOutcome, BodyError, Application]
    var attempt: ActivityAttempt
    try:
        attempt = ActivityAttempt(1)
        first = reserve.call(
            run.try_clone(), attempt, input^, context._graph.construction
        )
    except error:
        return .failure(
            FailureReason[BodyError].expected(BodyError.memory(error))
        )
    var waiting = context.bind(first^)
    __await waiting
    var first_exit: Exit[OrderOutcome, BodyError] = waiting.take_exit()
    var reserved: OrderOutcome
    try:
        reserved = first_exit^.take()
    except reason:
        return .failure(reason^)
    var receipt: SchemaString
    try:
        receipt = reserved^.take()
    except rejection:
        return .success(OrderOutcome.failure(rejection^))
    var second = delivery.call(
        run^, attempt, receipt^, context._graph.construction
    )
    var shipping = context.bind(second^)
    __await shipping
    return shipping.take_exit()


def body(
    plan: OrderPlan, var input: SchemaString
) -> Durable[OrderOutcome, BodyError, Application]:
    try:
        var args = (
            plan.construction.memory()
            .reserve[Optional[OrderArgs]]()
            .initialize(
                Optional[OrderArgs](
                    OrderArgs(
                        plan.reserve.try_clone(),
                        plan.delivery.try_clone(),
                        plan.run.try_clone(),
                        input^,
                    )
                )
            )
            .share()
        )
        var native = OrderBody(args^)
        return .from_body(plan.construction, plan.execution, native^)
    except error:
        return Durable[OrderOutcome, BodyError, Application].from_result_once(
            plan.construction, .failure(BodyError.memory(error))
        )


comptime Executable = TypedWorkflowDefinition[
    SchemaString,
    SchemaString,
    SchemaString,
    BodyError,
    Application,
    OrderPlan,
    body,
]
comptime RunError = WorkflowRunError[WorkflowError, BodyError]


def run_memory(error: MemoryError) -> RunError:
    return .engine(WorkflowError.from_memory(error))


def activity(
    name: StringSpan,
    delivery: Bool,
    namespace: KeyNamespace[Orders],
    memory: PreparedMemory,
    limits: ParseLimits,
) raises -> Activity:
    var id = WorkflowActivityId.from_stable(
        StableKey[Orders].new(namespace, name, memory)
    )
    var description = WorkflowActivity[SchemaString, SchemaString].from_codecs(
        id^, json_string(memory), json_string(memory), limits, memory
    )
    return Activity.from_codec(
        description^,
        json_string(memory),
        Service(memory.try_clone(), delivery),
        memory,
    )


def main() raises:
    var memory = PreparedMemory(4096, 65536)
    var limits = ParseLimits(4096, 16, 256, 64, 16)
    var namespace = KeyNamespace[Orders]("orders", memory)
    var run = WorkflowRunId.from_stable(
        StableKey[Orders].new(namespace, StringSpan("order-42"), memory)
    )
    var definition_id: WorkflowDefinitionId
    var version: WorkflowVersion
    var definition_bytes = immutable_bytes("fulfil-order".as_bytes(), memory)
    try:
        definition_id = WorkflowDefinitionId.from_bytes(definition_bytes^)
    except:
        raise Error("invalid workflow identity")
    try:
        version = WorkflowVersion(UInt32(1))
    except:
        raise Error("invalid workflow version")
    var definition = WorkflowDefinition[
        SchemaString, SchemaString, SchemaString
    ].from_codecs(
        definition_id^,
        version,
        json_string(memory),
        json_string(memory),
        json_string(memory),
        immutable_bytes("reserve-then-deliver/v1".as_bytes(), memory),
        limits,
        memory,
    )
    var plan = MemoryPlan(8 * 1024 * 1024)
    var cleanup_frames = (
        plan.partition(Partition[CleanupFrames](32, 65536))
        .select(RegionKey[CleanupFrames]())
        .try_clone()
    )
    var cleanup = PreparedCleanupConfig[BodyError].new(
        PreparedCleanupPool[BodyError].prepare(plan, 8, 16),
        cleanup_frames.try_clone(),
    )
    var scopes = PreparedScopePool[BodyError].prepare(
        plan, 2, PreparedScopeLimits(4, 1), memory
    )
    scopes = scopes^.with_cleanup(cleanup^)
    var execution = PreparedScopedExecution[BodyError].try_new(
        scopes, RunFrames(memory.try_clone(), cleanup_frames.try_clone())
    )
    var selected = EffectConstruction[BodyError, Application](
        memory.try_clone(), BodyError.memory
    )
    var order_plan = OrderPlan(
        activity("reserve-inventory", False, namespace, memory, limits),
        activity("arrange-delivery", True, namespace, memory, limits),
        run.try_clone(),
        selected^,
        execution^,
    )
    var executable = Executable.new(definition^, order_plan^, memory)
    var engine = Application.Engine.prepare(memory, 256, 4096, 16384)
    var env = Application(memory.try_clone(), engine^, 0)
    var construction = EffectConstruction[RunError, Application](
        memory.try_clone(), run_memory
    )
    var initial = executable.run(
        run.try_clone(),
        SchemaString.from_text("order-42", memory),
        construction,
    )
    var first_exit = initial^._unsafe_run_exit(env)
    var first: Executable.Result
    try:
        first = first_exit^.take()
    except:
        raise Error("order workflow failed")
    if not first.is_completed():
        raise Error("order did not complete")
    if env.service_calls != 2:
        raise Error("both activities must execute once")
    # Same durable identity and input replay the recorded completion, without service calls.
    var replay = executable.run(
        run^, SchemaString.from_text("order-42", memory), construction
    )
    var replay_exit = replay^._unsafe_run_exit(env)
    var completed: Executable.Result
    try:
        completed = replay_exit^.take()
    except:
        raise Error("order replay failed")
    if not completed.is_completed():
        raise Error("replay did not complete")
    if env.service_calls != 2:
        raise Error("replay repeated a service call")
