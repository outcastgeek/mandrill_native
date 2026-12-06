"""Regional complete snapshot reply admission and affine local Inspect dispatch."""
from effect.workflow.types import WorkflowOutcomeKind
from effect.cluster.cluster_workflow_engine import (
    ClusterWorkflowEngine,
    ClusterWorkflowError,
)
from std.testing import assert_equal, assert_true
from std.sys import size_of, align_of
from effect.workflow.proxy import (
    WorkflowProxy,
    WorkflowProxyError,
    WorkflowCommand,
    WorkflowStart,
    WorkflowComplete,
    WorkflowTransition,
    WorkflowActivity,
    WorkflowInspect,
    dispatch,
    WorkflowReply,
    WorkflowSnapshotReply,
    HasWorkflowReplyStorage,
    dispatch_inspect,
    Snapshot,
)
from effect.workflow.typed import (
    PreparedWorkflowEngine,
    WorkflowHandle,
    WorkflowRegistration,
    RecordedActivity,
)
from effect.workflow.identity import (
    WorkflowRunId,
    WorkflowDefinitionId,
    WorkflowActivityId,
    WorkflowVersion,
)
from effect.workflow.types import (
    HasWorkflowEngine,
    WorkflowError,
    EncodedWorkflowOutcome,
)
from effect.core.identity import _ErasedIdentity
from effect.core.outcome import Outcome
from effect.rpc.typed_operation import RpcOperation
from effect.rpc.typed_handler import RpcTypedRegistry
from effect.rpc.definition import OperationId, RpcVersion, RpcCallId
from effect.rpc.wire import RpcEnvelopePolicy, encode_request, decode_envelope
from effect.encoding.frame import FramePolicy, complete_frames
from effect.cluster.entity_dispatcher import (
    EntityDispatchError,
    EntityDispatcher,
)
from effect.schema.scalar import json_i64
from effect.schema.codec_parts.boxed import BoxedPureCodec
from effect.schema.issue import SchemaIssue, SchemaIssueKind
from effect.schema.json import JsonValue
from effect.schema.context import ParseLimits
from effect.workflow.codec import immutable_bytes
from effect.workflow.lifecycle_types import WorkflowCheckpoint, WorkflowStatus
from effect.core.computation import EffectConstruction
from effect.core.encoded import EncodedBytes
from effect.memory.storage import HasMemory, PreparedMemory
from effect.data.primary_key import KeyDomain, KeyNamespace, StableKey
from effect.cluster.typed import ClusterAddress, PreparedClusterStore
from effect.cluster.entity_proxy import ClusterClient, EntityProxy
from effect.cluster.client_types import ClusterClientError
from effect.cluster.types import (
    HasClusterMessageStore,
    ClusterError,
    AcceptancePolicy,
    MessageAcceptance,
    SavedReply,
)
from effect.cluster.identity import ClusterRequestId, ClusterObserverId
from effect.time.duration import UtcMillis
from effect.time.schedule import Duration
from effect.cluster.identity import (
    ClusterEntityType,
    ClusterEntityId,
    ClusterShardId,
)


struct Runs(KeyDomain):
    comptime TAG = "proxy-runs"


@fieldwise_init
struct Environment(
    HasClusterMessageStore,
    HasMemory,
    HasWorkflowEngine,
    HasWorkflowReplyStorage,
):
    comptime Engine = PreparedWorkflowEngine[EncodedBytes, 2, 2, 2]
    comptime Store = PreparedClusterStore[EncodedBytes, 2, 2]
    var frames: PreparedMemory
    var replies: PreparedMemory
    var engine: Self.Engine
    var store: Self.Store

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames

    def workflow_engine(ref self) -> ref[self] Self.Engine:
        return self.engine

    def cluster_message_store(ref self) -> ref[self] Self.Store:
        return self.store

    def workflow_reply_storage(ref self) -> ref[self] PreparedMemory:
        return self.replies


comptime ErrorType = ClusterWorkflowError[WorkflowError]


def named(run: WorkflowRunId) -> Bool:
    return len(run.as_bytes()) > 0


def execute(
    var command: WorkflowCommand,
    construction: EffectConstruction[ErrorType, Environment],
    mut env: Environment,
) raises -> WorkflowReply:
    var effect = dispatch[Environment](command^, construction)
    var outcome = effect._unsafe_run_exit(env)
    try:
        return outcome^.take()
    except:
        raise Error("dispatch failed")


def ready(var reply: WorkflowReply) raises -> Bool:
    var optional = reply^.into_snapshot()
    var regional = optional.take()
    return regional.as_snapshot().header.status.is_ready()


def engine_error(
    var command: WorkflowCommand,
    code: Int,
    construction: EffectConstruction[ErrorType, Environment],
    mut env: Environment,
) raises:
    var program = dispatch[Environment](command^, construction)
    var exit = program._unsafe_run_exit(env)
    try:
        _ = exit^.take()
    except reason:
        var selected: ErrorType
        try:
            selected = reason^.take_expected()
        except:
            raise Error("expected provider rejection")
        assert_true(selected.is_engine())
        assert_equal(selected.engine_error().code, code)
        return
    raise Error("expected rejected transition")


def rpc_operation(
    var template: WorkflowActivity, memory: PreparedMemory
) raises -> RpcOperation[WorkflowCommand, WorkflowReply, ErrorType]:
    # This fixture's explicit application schema is an Activity attempt at one
    # registered run/activity, an Accepted reply, and InputConsumed as domain error.
    var decoder = json_i64(memory)
    var encoder = json_i64(memory)
    var metadata = decoder.ast().try_clone()
    var run = template.run.try_clone()
    var record = template.record.try_clone()

    def decode_request(
        value: JsonValue,
    ) {var decoder^, var run^, var record^} -> Outcome[
        WorkflowCommand, SchemaIssue
    ]:
        var attempt: Int64
        try:
            attempt = decoder.decode_ref(value)
        except issue:
            return .failure(issue^)
        if attempt <= 0 or attempt > Int64(UInt32.max):
            return .failure(SchemaIssue(SchemaIssueKind.invalid_definition))
        try:
            var selected = record.try_clone()
            selected.attempt = UInt32(attempt)
            return .success(
                WorkflowCommand(WorkflowActivity(run.try_clone(), selected^))
            )
        except error:
            return .failure(SchemaIssue.backing(error))

    var encoding_run, encoding_record = template^.into_parts()

    def encode_request(
        value: WorkflowCommand,
    ) {var encoder^, var encoding_run^, var encoding_record^} -> Outcome[
        JsonValue, SchemaIssue
    ]:
        if not value._arm.isa[WorkflowActivity]():
            return .failure(SchemaIssue(SchemaIssueKind.invalid_definition))
        ref activity = value._arm[WorkflowActivity]
        if (
            not activity.run.equals(encoding_run)
            or not activity.record.identity.equals(encoding_record.identity)
            or not activity.record.encoded_input.equals(
                encoding_record.encoded_input
            )
            or not activity.record.outcome.equals(encoding_record.outcome)
            or activity.record.attempt == 0
        ):
            return .failure(SchemaIssue(SchemaIssueKind.invalid_definition))
        try:
            return .success(encoder.encode_ref(Int64(activity.record.attempt)))
        except issue:
            return .failure(issue^)

    var request = BoxedPureCodec[WorkflowCommand, JsonValue].with_ast(
        metadata^, decode_request^, encode_request^, memory
    )
    var reply_decoder = json_i64(memory)
    var reply_encoder = json_i64(memory)
    var reply_ast = reply_decoder.ast().try_clone()

    def decode_reply(
        value: JsonValue,
    ) {var reply_decoder^} -> Outcome[WorkflowReply, SchemaIssue]:
        var number: Int64
        try:
            number = reply_decoder.decode_ref(value)
        except issue:
            return .failure(issue^)
        if number != 1:
            return .failure(SchemaIssue(SchemaIssueKind.invalid_definition))
        return .success(WorkflowReply.accepted())

    def encode_reply(
        value: WorkflowReply,
    ) {var reply_encoder^} -> Outcome[JsonValue, SchemaIssue]:
        if value.kind() != WorkflowReply.Accepted:
            return .failure(SchemaIssue(SchemaIssueKind.invalid_definition))
        try:
            return .success(reply_encoder.encode_ref(Int64(1)))
        except issue:
            return .failure(issue^)

    var success = BoxedPureCodec[WorkflowReply, JsonValue].with_ast(
        reply_ast^, decode_reply^, encode_reply^, memory
    )
    var error_decoder = json_i64(memory)
    var error_encoder = json_i64(memory)
    var error_ast = error_decoder.ast().try_clone()

    def decode_error(
        value: JsonValue,
    ) {var error_decoder^} -> Outcome[ErrorType, SchemaIssue]:
        var number: Int64
        try:
            number = error_decoder.decode_ref(value)
        except issue:
            return .failure(issue^)
        if number != 0:
            return .failure(SchemaIssue(SchemaIssueKind.invalid_definition))
        return .success(ErrorType.input_consumed())

    def encode_error(
        value: ErrorType,
    ) {var error_encoder^} -> Outcome[JsonValue, SchemaIssue]:
        if not value.is_input_consumed():
            return .failure(SchemaIssue(SchemaIssueKind.invalid_definition))
        try:
            return .success(error_encoder.encode_ref(Int64(0)))
        except issue:
            return .failure(issue^)

    var errors = BoxedPureCodec[ErrorType, JsonValue].with_ast(
        error_ast^, decode_error^, encode_error^, memory
    )
    var id: OperationId
    var operation_bytes = immutable_bytes("workflow.control".as_bytes(), memory)
    try:
        id = OperationId.from_bytes(operation_bytes^)
    except:
        raise Error("operation id")
    var version: RpcVersion
    try:
        version = RpcVersion(UInt32(1))
    except:
        raise Error("operation version")
    return RpcOperation[WorkflowCommand, WorkflowReply, ErrorType].unary(
        id^,
        version,
        request^,
        success^,
        errors^,
        ParseLimits(4096, 16, 256, 64, 16),
        memory,
    )


def registered_call(
    var template: WorkflowActivity,
    namespace: KeyNamespace[Runs],
    construction: EffectConstruction[ErrorType, Environment],
    mut env: Environment,
) raises:
    var memory = env.frames.try_clone()
    var operation = rpc_operation(template^, memory)
    var handler = ClusterWorkflowEngine.handler[Environment](
        operation.try_clone(), construction
    )
    var registry = RpcTypedRegistry[
        WorkflowCommand, WorkflowReply, ErrorType, Environment, 2
    ].prepare(memory)
    var registration = registry.register(handler)
    assert_true(registration.is_success())
    var selected = registry.handler(
        operation.spec().id, operation.spec().version
    )
    var registered = selected.take()
    var scalar = json_i64(memory)
    var encoded: JsonValue
    try:
        encoded = scalar.encode_ref(Int64(1))
    except:
        raise Error("request scalar")
    var command: WorkflowCommand
    try:
        command = registered.operation().request_codec().decode_ref(encoded)
    except:
        raise Error("request codec")
    var program = registered.call(command^)
    var exit = program._unsafe_run_exit(env)
    var reply: WorkflowReply
    try:
        reply = exit^.take()
    except:
        raise Error("registered workflow call")
    assert_equal(reply.kind(), WorkflowReply.Accepted)
    var wire: JsonValue
    try:
        wire = registered.operation().success_codec().encode_ref(reply)
    except:
        raise Error("reply codec")
    var decoded: WorkflowReply
    try:
        decoded = operation.success_codec().decode_ref(wire)
    except:
        raise Error("reply decode")
    assert_equal(decoded.kind(), WorkflowReply.Accepted)
    var frame: FramePolicy
    try:
        frame = FramePolicy(16384)
    except:
        raise Error("frame policy")
    var policy = RpcEnvelopePolicy(
        frame^, ParseLimits(16384, 32, 1024, 256, 32)
    )
    var entity_bytes = immutable_bytes("workflow".as_bytes(), memory)
    var entity_type: ClusterEntityType
    try:
        entity_type = ClusterEntityType.from_bytes(entity_bytes^)
    except:
        raise Error("entity type")
    var address = ClusterAddress(
        entity_type.try_clone(),
        ClusterEntityId.from_stable(
            StableKey[Runs].new(namespace, UInt64(1), memory)
        ),
        ClusterShardId.from_stable(
            StableKey[Runs].new(namespace, UInt64(0), memory)
        ),
    )
    var dispatch_construction = EffectConstruction[
        EntityDispatchError, Environment
    ](memory.try_clone(), EntityDispatchError.memory)
    var addressed_registration = ClusterWorkflowEngine.dispatcher[Environment](
        policy,
        entity_type,
        operation.try_clone(),
        construction,
        dispatch_construction,
    )
    var addressed: EntityDispatcher[Environment]
    try:
        addressed = addressed_registration^.take()
    except:
        raise Error("addressed registration")
    var call_bytes = immutable_bytes("call-1".as_bytes(), memory)
    var call: RpcCallId
    try:
        call = RpcCallId.from_bytes(call_bytes^)
    except:
        raise Error("call id")
    var request_bytes: type_of(
        encode_request(operation.spec(), call, encoded, policy, memory)
    )
    try:
        request_bytes = encode_request(
            operation.spec(), call, encoded, policy, memory
        )
    except:
        raise Error("request wire")
    var addressed_program = addressed.execute(
        address.try_clone(), request_bytes.try_clone()
    )
    var addressed_exit = addressed_program._unsafe_run_exit(env)
    var saved: SavedReply[EncodedBytes]
    try:
        saved = addressed_exit^.take()
    except:
        raise Error("addressed workflow call")
    assert_equal(saved.kind, 0)
    var frames: type_of(complete_frames(saved.payload.as_span(), policy.frame))
    try:
        frames = complete_frames(saved.payload.as_span(), policy.frame)
    except:
        raise Error("reply frame")
    var envelope: type_of(decode_envelope(frames.payload, policy, memory))
    try:
        envelope = decode_envelope(frames.payload, policy, memory)
    except:
        raise Error("reply envelope")
    assert_true(envelope.kind.is_success())
    var addressed_reply: WorkflowReply
    try:
        addressed_reply = operation.success_codec().decode_ref(envelope.payload)
    except:
        raise Error("addressed reply codec")
    assert_equal(addressed_reply.kind(), WorkflowReply.Accepted)
    var wrong_address = ClusterAddress(
        address.entity_type.try_clone(),
        ClusterEntityId.from_stable(
            StableKey[Runs].new(namespace, UInt64(2), memory)
        ),
        address.shard.try_clone(),
    )
    var wrong = addressed.execute(wrong_address^, request_bytes^)
    var wrong_exit = wrong._unsafe_run_exit(env)
    var mismatch = False
    try:
        _ = wrong_exit^.take()
    except reason:
        try:
            mismatch = (
                reason^.take_expected().kind()
                == EntityDispatchError.AddressMismatch
            )
        except:
            raise Error("expected address rejection")
    assert_true(mismatch)
    var client = ClusterClient[
        WorkflowCommand, WorkflowReply, ErrorType, ClusterError
    ].new(operation.try_clone(), policy.copy())
    var entity = EntityProxy[
        WorkflowCommand, WorkflowReply, ErrorType, ClusterError
    ].from_client(address.try_clone(), client^, memory)
    var proxy = WorkflowProxy[ErrorType, ClusterError].new(entity^)
    var proxy_construction = EffectConstruction[
        WorkflowProxyError[ClusterError], Environment
    ](memory.try_clone(), WorkflowProxyError[ClusterError].from_memory)
    var client_construction = EffectConstruction[
        ClusterClientError[ClusterError], Environment
    ](memory.try_clone(), ClusterClientError[ClusterError].from_memory)
    var request = ClusterRequestId.from_stable(
        StableKey[Runs].new(namespace, UInt64(20), memory)
    )
    var observer = ClusterObserverId.from_stable(
        StableKey[Runs].new(namespace, UInt64(21), memory)
    )
    var submission: WorkflowCommand
    try:
        submission = operation.request_codec().decode_ref(encoded)
    except:
        raise Error("client request codec")
    var acceptance: AcceptancePolicy
    try:
        acceptance = AcceptancePolicy(
            Duration.from_milliseconds(60000),
            Duration.from_milliseconds(60000),
            UInt32(3),
            AcceptancePolicy.Reject,
        )
    except:
        raise Error("acceptance policy")
    var submit = proxy.submit[Environment](
        proxy_construction,
        client_construction,
        request.try_clone(),
        submission^,
        call.try_clone(),
        UtcMillis(0),
        acceptance,
    )
    var submitted = submit._unsafe_run_exit(env)
    var accepted: MessageAcceptance
    try:
        accepted = submitted^.take()
    except:
        raise Error("proxy submit")
    assert_equal(accepted.kind, MessageAcceptance.Accepted)
    var polling = proxy.poll[Environment](
        proxy_construction,
        client_construction,
        request.try_clone(),
        observer.try_clone(),
        call.try_clone(),
    )
    var polled = polling._unsafe_run_exit(env)
    var pending = False
    try:
        pending = polled^.take().is_pending()
    except:
        raise Error("proxy poll")
    assert_true(pending)
    var acknowledging = proxy.acknowledge_reply[Environment](
        proxy_construction, client_construction, request^, observer^
    )
    var acknowledged = acknowledging._unsafe_run_exit(env)
    var invalid_ack = False
    try:
        _ = acknowledged^.take()
    except reason:
        try:
            var proxy_err = reason^.take_expected()
            invalid_ack = (
                proxy_err.is_cluster() and proxy_err.cluster_error().is_store()
            )
        except:
            raise Error("expected proxy store rejection while pending")
    assert_true(invalid_ack)
    var wrong_command = WorkflowCommand(
        WorkflowInspect(
            WorkflowRunId.from_stable(
                StableKey[Runs].new(namespace, UInt64(2), memory)
            )
        )
    )
    var denied = proxy.submit[Environment](
        proxy_construction,
        client_construction,
        ClusterRequestId.from_stable(
            StableKey[Runs].new(namespace, UInt64(22), memory)
        ),
        wrong_command^,
        call^,
        UtcMillis(1),
        acceptance,
    )
    var denied_exit = denied._unsafe_run_exit(env)
    var identity_mismatch = False
    try:
        _ = denied_exit^.take()
    except reason:
        try:
            identity_mismatch = (
                reason^.take_expected().is_entity_identity_mismatch()
            )
        except:
            raise Error("expected proxy identity mismatch")
    assert_true(identity_mismatch)


def main() raises:
    var memory = PreparedMemory(512, 32768)
    var replies = PreparedMemory(
        1, size_of[Snapshot](), max(64, align_of[Snapshot]())
    )
    var engine = Environment.Engine.prepare(memory, 256, 4096, 16)
    var namespace = KeyNamespace[Runs]("runs", memory)
    var run = WorkflowRunId.from_stable(
        StableKey[Runs].new(namespace, UInt64(1), memory)
    )
    var definition: WorkflowDefinitionId
    var version: WorkflowVersion
    var name = immutable_bytes("proxy".as_bytes(), memory)
    try:
        definition = WorkflowDefinitionId.from_bytes(name^)
    except:
        raise Error("definition")
    try:
        version = WorkflowVersion(UInt32(1))
    except:
        raise Error("version")
    var registration = WorkflowRegistration(
        definition.try_clone(),
        version,
        immutable_bytes("v1".as_bytes(), memory),
    )
    var handle = WorkflowHandle(run.try_clone(), definition^, version)
    try:
        engine.register_now(registration^._erase())
    except:
        raise Error("registration")
    var input = immutable_bytes("null".as_bytes(), memory)
    var store = Environment.Store.prepare(memory, 256, 32768)
    var env = Environment(memory.try_clone(), replies^, engine^, store^)
    var construction = EffectConstruction[ErrorType, Environment](
        memory.try_clone(), ErrorType.memory
    )
    var starting = WorkflowCommand(WorkflowStart(handle^, input^))
    assert_true(ready(execute(starting^, construction, env)))
    var activity = WorkflowActivityId.from_stable(
        StableKey[Runs].new(namespace, UInt64(3), memory)
    )
    var record = RecordedActivity(
        activity^,
        UInt32(1),
        immutable_bytes("null".as_bytes(), memory),
        EncodedWorkflowOutcome(
            WorkflowOutcomeKind.Succeeded,
            immutable_bytes("null".as_bytes(), memory),
        ),
    )
    var rpc_template = WorkflowActivity(run.try_clone(), record.try_clone())
    var recorded = execute(
        WorkflowCommand(WorkflowActivity(run.try_clone(), record^)),
        construction,
        env,
    )
    assert_equal(recorded.kind(), WorkflowReply.Accepted)
    registered_call(rpc_template^, namespace, construction, env)
    var command = WorkflowCommand(WorkflowInspect(run.try_clone()))
    assert_true(command.with_run[Bool, type_of(named)](named))
    var entity_type: ClusterEntityType
    var entity_type_bytes = immutable_bytes("workflow".as_bytes(), memory)
    try:
        entity_type = ClusterEntityType.from_bytes(entity_type_bytes^)
    except:
        raise Error("entity type")
    var address = ClusterAddress(
        entity_type^,
        ClusterEntityId.from_stable(
            StableKey[Runs].new(namespace, UInt64(1), memory)
        ),
        ClusterShardId.from_stable(
            StableKey[Runs].new(namespace, UInt64(0), memory)
        ),
    )
    assert_true(ClusterWorkflowEngine.accepts(address, command))
    var other = WorkflowCommand(
        WorkflowInspect(
            WorkflowRunId.from_stable(
                StableKey[Runs].new(namespace, UInt64(2), memory)
            )
        )
    )
    assert_true(not ClusterWorkflowEngine.accepts(address, other))
    var inspect = dispatch_inspect[Environment](
        WorkflowInspect(run.try_clone()), construction
    )
    var exit = inspect._unsafe_run_exit(env)
    var reply: WorkflowReply
    try:
        reply = exit^.take()
    except:
        raise Error("inspect failed")
    assert_equal(reply.kind(), WorkflowReply.Snapshot)
    var maybe_regional = reply^.into_snapshot()
    var regional = maybe_regional.take()
    assert_equal(len(regional.as_snapshot().activities), 1)
    assert_equal(len(regional.as_snapshot().children), 0)
    var snapshot = regional^.into_snapshot()
    assert_true(snapshot.header.status.is_ready())
    var consumed = inspect._unsafe_run_exit(env)
    var rejected = False
    try:
        _ = consumed^.take()
    except reason:
        try:
            var expected = reason^.take_expected()
            rejected = expected.is_input_consumed()
        except:
            raise Error("expected consumed command")
    assert_true(rejected)

    var blocker = env.replies.reserve[Snapshot]()
    var unknown = WorkflowRunId.from_stable(
        StableKey[Runs].new(namespace, UInt64(2), memory)
    )
    var unknown_handle = WorkflowHandle(
        unknown.try_clone(),
        snapshot.header.handle.definition.try_clone(),
        version,
    )
    var refused = dispatch[Environment](
        WorkflowCommand(
            WorkflowStart(
                unknown_handle^, immutable_bytes("null".as_bytes(), memory)
            )
        ),
        construction,
    )
    var rejected_exit = refused._unsafe_run_exit(env)
    var memory_refused = False
    try:
        _ = rejected_exit^.take()
    except reason:
        try:
            memory_refused = reason^.take_expected().is_memory()
        except:
            raise Error("expected memory error")
    assert_true(memory_refused)
    var key = _ErasedIdentity.from_stable[WorkflowRunId.RoleType, 1](unknown^)
    var absent = False
    try:
        absent = not Bool(env.engine.inspect_now(key))
    except:
        raise Error("inspect unknown")
    assert_true(absent)
    _ = blocker^
    var completed = execute(
        WorkflowCommand(
            WorkflowComplete(
                run.try_clone(),
                EncodedWorkflowOutcome(
                    WorkflowOutcomeKind.Succeeded,
                    immutable_bytes("null".as_bytes(), memory),
                ),
            )
        ),
        construction,
        env,
    )
    var completed_optional = completed^.into_snapshot()
    var completed_regional = completed_optional.take()
    assert_true(completed_regional.as_snapshot().header.status.is_completed())

    var completed_snapshot = completed_regional^.into_snapshot()
    var wrong = WorkflowCheckpoint(
        WorkflowStatus[EncodedBytes].completed(
            EncodedWorkflowOutcome(
                WorkflowOutcomeKind.Succeeded,
                immutable_bytes("false".as_bytes(), memory),
            )
        ),
        completed_snapshot.header.execution,
    )
    engine_error(
        WorkflowCommand(
            WorkflowTransition(
                run.try_clone(), wrong^, WorkflowStatus[EncodedBytes].ready()
            )
        ),
        WorkflowError.StateConflict,
        construction,
        env,
    )
    var matching = completed_snapshot.header.checkpoint()
    engine_error(
        WorkflowCommand(
            WorkflowTransition(
                run^, matching^, WorkflowStatus[EncodedBytes].ready()
            )
        ),
        WorkflowError.TerminalRun,
        construction,
        env,
    )
