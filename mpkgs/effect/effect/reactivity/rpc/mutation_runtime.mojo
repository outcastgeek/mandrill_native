"""Acknowledgement, invalidation and after phases on the canonical Effect graph.

All mapping targets are acquired before entering the client. The outer same-E
mapper has no cleanup-copy demand and rewrites errors in their original cells.
A fresh stage belongs to one consumed invocation, never to a reusable atom.
"""
from std.atomic import Atomic
from std.builtin.rebind import rebind_var
from .mutation_mode import MutationMode
from .mutation_memory import MutationMemory
from ..invalidation import InvalidationError
from ...core.computation import Effect, Exit
from ...core.outcome import FailureReason, Defect, LibraryDefect
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...memory.cleanup import PreparedCleanupConfig, PreparedExitMapper
from ...memory.storage import PreparedMemory, SharedSlot, MemoryError
from ...concurrent.pub_sub import PublishReport


@fieldwise_init
struct _Stage[F: MutationMode](Movable, UnsafeAuditedCapture):
    var phase: Atomic[Int64]
    var after_capacity: Optional[def(MemoryError) thin -> Self.F.AfterError]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.F.AfterError]()
        # The thin capacity function has no borrowed or owned environment.


@fieldwise_init
struct _Mapper[E: Movable & Deinitable](Movable):
    var owner: SharedSlot[Optional[PreparedExitMapper[Self.E]]]

    @staticmethod
    def prepare(
        config: PreparedCleanupConfig[Self.E], controls: PreparedMemory
    ) raises MemoryError -> Self:
        var mapper = PreparedExitMapper[Self.E].admit(config, controls)
        return Self(
            controls.reserve[Optional[PreparedExitMapper[Self.E]]]()
            .initialize(Optional(mapper^))
            .share()
        )

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.owner.try_clone())

    def map[
        A: Movable & Deinitable,
        SourceError: Movable & Deinitable,
        F: def(var SourceError) -> Self.E,
    ](self, var outcome: Exit[A, SourceError], mapping: F) -> Exit[A, Self.E]:
        # This private cell belongs to one invocation and this one graph node.
        # No atom/client owner can access or share its mutable mapper payload.
        var pointer = self.owner._unsafe_mut_pointer()
        var claimed = pointer.unsafe_take_pointee()
        pointer.unsafe_write(Optional[PreparedExitMapper[Self.E]]())
        if claimed:
            return claimed.take().map(outcome^, mapping)
        return .failure(
            FailureReason[Self.E].defected(
                Defect.library(LibraryDefect.SyncCallbackConsumed)
            )
        )


def _memory[F: MutationMode](error: MemoryError) -> F.Error:
    return F.memory(error.copy())


def _client[F: MutationMode](var error: F.Client.ClientError) -> F.Error:
    return F.client(error^)


def _invalidation[F: MutationMode](var error: InvalidationError) -> F.Error:
    return F.invalidation(error^)


def _after[F: MutationMode](var error: F.AfterError) -> F.Error:
    return F.after(error^)


def _consumed[F: MutationMode]() -> F.Error:
    return F.consumed()


def validate_bound[
    E: Movable & Deinitable
](cleanup: PreparedCleanupConfig[E], bound: Int) raises MemoryError:
    if bound < 0:
        raise MemoryError(MemoryError.UnsupportedRunContract)
    PreparedExitMapper[E].validate_bound(cleanup, bound)


def _mark[
    F: MutationMode,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    phase: Int64,
](stage: SharedSlot[_Stage[F]], var outcome: Exit[A, E]) -> Exit[A, E]:
    if outcome.is_success():
        stage._unsafe_mut_pointer()[].phase.store(phase)
    return outcome^


def _map_client[
    F: MutationMode
](
    mapper: _Mapper[F.Error], var outcome: Exit[F.Raw, F.Client.ClientError]
) -> Exit[F.Raw, F.Error]:
    return mapper.map(outcome^, _client[F])


def _map_invalidation[
    F: MutationMode
](
    mapper: _Mapper[F.Error],
    var outcome: Exit[Optional[PublishReport], InvalidationError],
) -> Exit[Optional[PublishReport], F.Error]:
    return mapper.map(outcome^, _invalidation[F])


def _map_after[
    F: MutationMode
](
    mapper: _Mapper[F.Error], var outcome: Exit[F.Client.Response, F.AfterError]
) -> Exit[F.Client.Response, F.Error]:
    return mapper.map(outcome^, _after[F])


def _classify[
    F: MutationMode
](stage: SharedSlot[_Stage[F]], var error: F.Error) -> F.Error:
    var memory: MemoryError
    try:
        memory = F.take_memory(error^)
    except other:
        return other^
    var phase = stage.value().phase.load()
    if phase == 0:
        return F.memory(memory^)
    comptime if F.has_after:
        if phase >= 2:
            return F.after(stage.value().after_capacity.value()(memory))
    return F.invalidation(InvalidationError.from_memory(memory^))


@fieldwise_init
struct _Complete[F: MutationMode](Movable):
    var carry: SharedSlot[Optional[Self.F.Raw]]
    var continuation: Effect[
        Self.F.Raw, Self.F.Error, Self.F.Client.Environment
    ]
    var memory: MutationMemory[Self.F]


def _restore[
    F: MutationMode
](
    carry: SharedSlot[Optional[F.Raw]],
    var outcome: Exit[Optional[PublishReport], F.Error],
) -> Exit[F.Raw, F.Error]:
    try:
        _ = outcome^.take()
    except reason:
        return .failure(reason^)
    var pointer = carry._unsafe_mut_pointer()
    var value = pointer.unsafe_take_pointee()
    pointer.unsafe_write(Optional[F.Raw]())
    if value:
        return .success(value.take())
    return .failure(FailureReason[F.Error].expected(F.consumed()))


def _continue[
    F: MutationMode
](
    capture: _Complete[F], var value: F.Raw, mut env: F.Client.Environment
) -> Effect[F.Raw, F.Error, F.Client.Environment]:
    capture.carry._unsafe_mut_pointer()[] = value^
    try:
        return capture.continuation.try_clone_shared()
    except error:
        return .construction_refused(capture.memory.construction, error^)


@fieldwise_init
struct _After[F: MutationMode](Movable):
    var callback: Self.F.After
    var mapper: _Mapper[Self.F.Error]
    var memory: MutationMemory[Self.F]


def _run_after[
    F: MutationMode
](
    capture: _After[F], var value: F.Raw, mut env: F.Client.Environment
) -> Effect[F.Client.Response, F.Error, F.Client.Environment]:
    var program = capture.callback(value^)
    try:
        validate_bound(capture.memory.cleanup, program._unsafe_cleanup_bound)
    except error:
        var refused = F.after(capture.memory.after_capacity.value()(error))
        var controls: PreparedMemory
        try:
            controls = capture.memory.construction.memory().try_clone()
        except failure:
            return .construction_refused(capture.memory.construction, failure^)
        return Effect[
            F.Client.Response, F.Error, F.Client.Environment
        ].fail_once[_memory[F]](refused^, controls)
    var mapper: _Mapper[F.Error]
    try:
        mapper = capture.mapper.try_clone()
    except error:
        return .construction_refused(capture.memory.construction, error^)
    return program^.fold_exit_with_storage[
        _Mapper[F.Error], F.Client.Response, F.Error, _map_after[F]
    ](capture.memory.construction, mapper^)


@fieldwise_init
struct Invocation[F: MutationMode](Movable):
    var client: Effect[
        Self.F.Raw, Self.F.Client.ClientError, Self.F.Client.Environment
    ]
    var invalidation: Effect[
        Optional[PublishReport], InvalidationError, Self.F.Client.Environment
    ]
    var after: Self.F.After
    var memory: MutationMemory[Self.F]

    def into_parts(
        deinit self,
    ) -> Tuple[
        Effect[
            Self.F.Raw, Self.F.Client.ClientError, Self.F.Client.Environment
        ],
        Effect[
            Optional[PublishReport],
            InvalidationError,
            Self.F.Client.Environment,
        ],
        Self.F.After,
        MutationMemory[Self.F],
    ]:
        return self.client^, self.invalidation^, self.after^, self.memory^


def _take[
    F: MutationMode
](var value: Invocation[F], mut env: F.Client.Environment) -> Exit[
    Invocation[F], F.Error
]:
    return .success(value^)


def _start[
    F: MutationMode
](
    unused: NoneType, var input: Invocation[F], mut env: F.Client.Environment
) -> Effect[F.Client.Response, F.Error, F.Client.Environment]:
    var client, invalidation, after, memory = input^.into_parts()
    var controls: PreparedMemory
    var stage: SharedSlot[_Stage[F]]
    var client_mapper: _Mapper[F.Error]
    var invalidation_mapper: _Mapper[F.Error]
    var after_mapper: Optional[_Mapper[F.Error]] = None
    var carry: SharedSlot[Optional[F.Raw]]
    try:
        controls = memory.construction.memory().try_clone()
        stage = (
            controls.reserve[_Stage[F]]()
            .initialize(
                _Stage[F](Atomic[Int64](0), memory.after_capacity.copy())
            )
            .share()
        )
        client_mapper = _Mapper[F.Error].prepare(memory.cleanup, controls)
        invalidation_mapper = _Mapper[F.Error].prepare(memory.cleanup, controls)
        comptime if F.has_after:
            after_mapper = _Mapper[F.Error].prepare(memory.cleanup, controls)
        carry = controls.reserve[Optional[F.Raw]]().initialize(None).share()
    except error:
        return .construction_refused(memory.construction, error^)
    try:
        # These success-only marks preserve the exact original exit cell. They are
        # before any post-response error mapping or bind admission can refuse.
        var acknowledged = client^.fold_exit_with_unclassified[
            SharedSlot[_Stage[F]],
            F.Raw,
            _mark[F, F.Raw, F.Client.ClientError, 1],
        ](stage.try_clone(), controls)
        var call = acknowledged^.fold_exit_with_storage[
            _Mapper[F.Error], F.Raw, F.Error, _map_client[F]
        ](memory.construction, client_mapper^)
        comptime if F.has_after:
            invalidation = invalidation^.fold_exit_with_unclassified[
                SharedSlot[_Stage[F]],
                Optional[PublishReport],
                _mark[F, Optional[PublishReport], InvalidationError, 2],
            ](stage.try_clone(), controls)
        var invalidated = invalidation^.fold_exit_with_storage[
            _Mapper[F.Error],
            Optional[PublishReport],
            F.Error,
            _map_invalidation[F],
        ](memory.construction, invalidation_mapper^)
        var restored = invalidated^.fold_exit_with_storage[
            SharedSlot[Optional[F.Raw]], F.Raw, F.Error, _restore[F]
        ](memory.construction, carry.try_clone())
        var shared_restored = restored._try_clone_preserving_refusal(controls)
        var next = _Complete[F](carry^, shared_restored^, memory.try_clone())
        var raw = call^.flat_map_with_storage[
            _Complete[F], F.Raw, _continue[F]
        ](memory.construction, next^)
        var result: Effect[F.Client.Response, F.Error, F.Client.Environment]
        comptime if F.has_after:
            var transform = _After[F](
                after^, after_mapper.take(), memory.try_clone()
            )
            result = raw^.flat_map_with_storage[
                _After[F], F.Client.Response, _run_after[F]
            ](memory.construction, transform^)
        else:
            comptime assert (
                F.Raw == F.Client.Response
            ), "normal mutation preserves its response type"
            result = rebind_var[
                Effect[F.Client.Response, F.Error, F.Client.Environment]
            ](raw^)
        # Same-error mapping reuses complete cleanup custody. Its preparation/output
        # is part of this known graph before the first client node is entered.
        result = result^.map_error_with_storage[
            SharedSlot[_Stage[F]], F.Error, _classify[F]
        ](memory.construction, stage^)
        result._unsafe_cleanup_bound = memory.cleanup.retained_entries()
        return result^
    except error:
        return .construction_refused(memory.construction, error^)


def execute[
    F: MutationMode
](var input: Invocation[F]) -> Effect[
    F.Client.Response, F.Error, F.Client.Environment
]:
    var construction: type_of(input.memory.construction)
    var storage: PreparedMemory
    try:
        construction = input.memory.construction.try_clone()
        storage = construction.memory().try_clone()
    except error:
        return .construction_refused(input.memory.construction, error^)
    var first = Effect[
        Invocation[F], F.Error, F.Client.Environment
    ].once_reason_with_storage[Invocation[F], _take[F], _consumed[F]](
        construction, input^
    )
    first._unsafe_cleanup_bound = 0
    var composed = first^.flat_map_with_storage[
        NoneType, F.Client.Response, _start[F]
    ](construction, None)
    try:
        return composed._try_clone_preserving_refusal(storage)
    except error:
        return .construction_refused(construction, error^)
