"""Ordered owned loader input and preadmitted per-position completion writers."""
from ..core.capture import require_owned_capture, UnsafeAuditedCapture
from ..core.computation import Exit
from ..core.outcome import FailureReason
from ..memory.storage import PreparedMemory, SharedSlot, MemoryError
from ..memory.buffer import PreparedValues
from ._request_roles import RequestResolverError, _PublicationFailure
from .request_mapping import PreparedCompletion
from ._request_storage import _PreparedPools


@fieldwise_init
struct _Position[
    Q: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](Movable):
    var request: Optional[Self.Q]
    var outcome: Optional[Exit[Self.A, Self.E]]
    var completion: Optional[PreparedCompletion[Self.A, Self.E]]


struct _Table[
    Q: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](Movable):
    var positions: PreparedValues[_Position[Self.Q, Self.A, Self.E]]
    var mapped: Optional[
        PreparedValues[Exit[SharedSlot[Self.A], RequestResolverError[Self.E]]]
    ]
    var publication: Optional[SharedSlot[_PublicationFailure[Self.E]]]
    var task_publication: Optional[SharedSlot[_PublicationFailure[Self.E]]]
    var first_copy: Optional[PreparedCompletion[Self.A, Self.E]]

    def __init__(
        out self,
        memory: PreparedMemory,
        count: Int,
        cleanup_count: Int,
        pools: Optional[_PreparedPools[Self.A, Self.E]] = None,
    ) raises MemoryError:
        if count < 0 or cleanup_count < -1:
            raise MemoryError(MemoryError.InvalidRange)
        self.positions = PreparedValues[_Position[Self.Q, Self.A, Self.E]](
            memory, count
        )
        self.mapped = PreparedValues[
            Exit[SharedSlot[Self.A], RequestResolverError[Self.E]]
        ](memory, count)
        self.publication = (
            memory.reserve[_PublicationFailure[Self.E]]()
            .initialize(_PublicationFailure[Self.E]())
            .share()
        )
        self.task_publication = self.publication.value().try_clone()
        if pools:
            self.first_copy = PreparedCompletion[Self.A, Self.E].diagnostics(
                memory, pools.value()
            )
        else:
            self.first_copy = PreparedCompletion[
                Self.A, Self.E
            ].dynamic_diagnostics(memory)
        self.first_copy.value()._attach_publication(
            self.publication.value().try_clone()
        )
        for _ in range(count):
            var completion: PreparedCompletion[Self.A, Self.E]
            if pools:
                completion = PreparedCompletion[Self.A, Self.E](
                    memory, pools.value()
                )
            else:
                completion = PreparedCompletion[Self.A, Self.E](
                    memory, cleanup_count
                )
            completion._attach_publication(self.publication.value().try_clone())
            self.positions.append(
                _Position[Self.Q, Self.A, Self.E](None, None, completion^)
            )

    def install(mut self, index: Int, var value: Self.Q) raises MemoryError:
        if index < 0 or index >= len(self.positions):
            raise MemoryError(
                MemoryError.InvalidRange, index, len(self.positions)
            )
        ref position = self.positions.mutable_span()[index]
        if position.request:
            raise MemoryError(MemoryError.Busy)
        position.request = value^

    def _unsafe_install_admitted(mut self, index: Int, var value: Self.Q):
        # Internal resolver staging already checked the complete group range;
        # no callback has observed it, and each position is written once.
        self.positions.mutable_span()[index].request = value^

    def take_request(
        mut self, index: Int
    ) raises MemoryError -> Optional[Self.Q]:
        if index < 0 or index >= len(self.positions):
            raise MemoryError(
                MemoryError.InvalidRange, index, len(self.positions)
            )
        ref position = self.positions.mutable_span()[index]
        return position.request.take() if position.request else None

    def put(
        mut self, index: Int, var outcome: Exit[Self.A, Self.E]
    ) raises MemoryError:
        if index < 0 or index >= len(self.positions):
            raise MemoryError(
                MemoryError.InvalidRange, index, len(self.positions)
            )
        ref position = self.positions.mutable_span()[index]
        if position.outcome:
            raise MemoryError(MemoryError.InvalidRange)
        position.outcome = outcome^

    def take_mapped(
        mut self,
    ) -> Optional[
        PreparedValues[Exit[SharedSlot[Self.A], RequestResolverError[Self.E]]]
    ]:
        return self.mapped.take() if self.mapped else None

    def verify_outcomes(self) -> Bool:
        """Check the complete publication range before transferring any output.
        """
        for index in range(len(self.positions)):
            ref position = self.positions.as_span()[index]
            if not position.outcome or not position.completion:
                return False
        return True

    def verify_completions(self) -> Bool:
        for index in range(len(self.positions)):
            if not self.positions.as_span()[index].completion:
                return False
        return True

    def map_position(
        mut self, index: Int
    ) -> Exit[SharedSlot[Self.A], RequestResolverError[Self.E]]:
        ref position = self.positions.mutable_span()[index]
        if not position.outcome or not position.completion:
            return Exit[
                SharedSlot[Self.A], RequestResolverError[Self.E]
            ].failure(
                FailureReason[RequestResolverError[Self.E]].expected(
                    RequestResolverError[Self.E].uncompleted()
                )
            )
        var completed = position.completion.take()
        return completed^.complete(position.outcome.take())

    def map_batch_failure(
        mut self, var reason: FailureReason[RequestResolverError[Self.E]]
    ) -> Exit[
        PreparedResolvedBatch[Self.A, Self.E], RequestResolverError[Self.E]
    ]:
        comptime Error = RequestResolverError[Self.E]
        if not self.publication or not self.mapped:
            return Exit[PreparedResolvedBatch[Self.A, Self.E], Error].failure(
                reason^
            )
        var owner = self.publication.take()
        var duplicate = owner._unsafe_mut_pointer()[].install(reason^)
        if duplicate:
            return Exit[PreparedResolvedBatch[Self.A, Self.E], Error].failure(
                duplicate.take()
            )
        if not self.verify_completions():
            return Exit[PreparedResolvedBatch[Self.A, Self.E], Error].failure(
                FailureReason[Error].expected(
                    Error.memory_with_publication(
                        MemoryError(MemoryError.MissingRuntimeStorage), owner^
                    )
                )
            )
        var result = self.mapped.take()
        for index in range(len(self.positions)):
            ref position = self.positions.mutable_span()[index]
            if not position.completion:
                return Exit[
                    PreparedResolvedBatch[Self.A, Self.E], Error
                ].failure(
                    FailureReason[Error].expected(
                        Error.memory_with_publication(
                            MemoryError(MemoryError.InvalidRange), owner^
                        )
                    )
                )
            var completion = position.completion.take()
            var failure = completion^._clone_publication(
                owner.value().reason.value()
            )
            try:
                result.append(Exit[SharedSlot[Self.A], Error].failure(failure^))
            except error:
                return Exit[
                    PreparedResolvedBatch[Self.A, Self.E], Error
                ].failure(
                    FailureReason[Error].expected(
                        Error.memory_with_publication(error^, owner^)
                    )
                )
        _ = owner
        return Exit[PreparedResolvedBatch[Self.A, Self.E], Error].success(
            PreparedResolvedBatch(result^)
        )

    def map_failure_for_task(
        mut self, var reason: FailureReason[RequestResolverError[Self.E]]
    ) -> Exit[
        Tuple[
            PreparedResolvedBatch[Self.A, Self.E],
            FailureReason[RequestResolverError[Self.E]],
        ],
        RequestResolverError[Self.E],
    ]:
        var canonical = self.task_publication.take()
        var mapped = self.map_batch_failure(reason^)
        var result: PreparedResolvedBatch[Self.A, Self.E]
        try:
            result = mapped^.take()
        except failure:
            return Exit[
                Tuple[
                    PreparedResolvedBatch[Self.A, Self.E],
                    FailureReason[RequestResolverError[Self.E]],
                ],
                RequestResolverError[Self.E],
            ].failure(failure^)
        # Normal publication transfers the original mapped report to the
        # native task, rather than spending another cleanup-copy quota. If an
        # alias clone refused, its preheld publication owner preserves that
        # original and task completion reports the same exact refusal.
        var refusal: Optional[MemoryError] = None
        for position in range(len(result._values)):
            ref item = result._values.as_span()[position]
            var found = item.visit(
                lambda (value: SharedSlot[Self.A]) -> Optional[
                    MemoryError
                ]: None,
                Self._publication_refusal,
            )
            if found:
                refusal = found.take()
                break
        var task_reason: FailureReason[RequestResolverError[Self.E]]
        if refusal:
            task_reason = FailureReason[RequestResolverError[Self.E]].expected(
                RequestResolverError[Self.E].memory_with_publication(
                    refusal.take(), canonical^
                )
            )
        else:
            task_reason = canonical._unsafe_mut_pointer()[].reason.take()
            _ = canonical^
        return Exit[
            Tuple[
                PreparedResolvedBatch[Self.A, Self.E],
                FailureReason[RequestResolverError[Self.E]],
            ],
            RequestResolverError[Self.E],
        ].success((result^, task_reason^))

    @staticmethod
    def _publication_refusal(
        reason: FailureReason[RequestResolverError[Self.E]],
    ) -> Optional[MemoryError]:
        def expected(
            error: RequestResolverError[Self.E],
        ) -> Optional[MemoryError]:
            if error._publication:
                return error.memory_error()
            return None

        from ..core.outcome import (
            Refusal,
            Defect,
            ProviderFailure,
            Finalization,
        )

        return reason.visit(
            expected,
            lambda (value: Refusal) -> Optional[MemoryError]: None,
            lambda () -> Optional[MemoryError]: None,
            lambda (value: ProviderFailure) -> Optional[MemoryError]: None,
            lambda (value: Defect) -> Optional[MemoryError]: None,
            lambda (
                value: Finalization[RequestResolverError[Self.E]]
            ) -> Optional[MemoryError]: None,
        )

    def map_source_failure(
        mut self, var reason: FailureReason[Self.E]
    ) -> FailureReason[RequestResolverError[Self.E]]:
        ref first = self.positions.mutable_span()[0]
        var source = first.completion.take()
        first.completion = self.first_copy.take()
        return source^.map_failure(reason^, True)


struct PreparedResolvedBatch[A: Movable & Deinitable, E: Movable & Deinitable](
    Movable, Sized, UnsafeAuditedCapture
):
    var _values: PreparedValues[
        Exit[SharedSlot[Self.A], RequestResolverError[Self.E]]
    ]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()

    def __init__(
        out self,
        var values: PreparedValues[
            Exit[SharedSlot[Self.A], RequestResolverError[Self.E]]
        ],
    ):
        self._values = values^

    def __len__(self) -> Int:
        return len(self._values)

    def is_empty(self) -> Bool:
        return len(self) == 0

    def pop_front(
        mut self,
    ) -> Optional[Exit[SharedSlot[Self.A], RequestResolverError[Self.E]]]:
        return self._values.pop_front()

    def with_item[
        V: Movable,
        Inspect: def(
            Exit[SharedSlot[Self.A], RequestResolverError[Self.E]]
        ) -> V,
    ](self, index: Int, inspect: Inspect) raises MemoryError -> V:
        return inspect(self._values.get(index))


struct PreparedRequestBatch[
    Q: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](Movable, Sized, UnsafeAuditedCapture):
    """A linear ordered writer. Returning another writer does not match identity.
    """

    var _table: SharedSlot[_Table[Self.Q, Self.A, Self.E]]
    var _count: Int
    var _filled: Int
    var _read: Int
    var _written: Int
    var _failure: Optional[MemoryError]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Q]()
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()

    def __init__(
        out self,
        memory: PreparedMemory,
        count: Int,
        cleanup_count: Int,
        pools: Optional[_PreparedPools[Self.A, Self.E]] = None,
    ) raises MemoryError:
        Self.audit_capture()
        if count < 0 or cleanup_count < -1:
            raise MemoryError(MemoryError.InvalidRange)
        var record = memory.reserve[_Table[Self.Q, Self.A, Self.E]]()
        self._table = (
            record
            ^.initialize(
                _Table[Self.Q, Self.A, Self.E](
                    memory, count, cleanup_count, pools
                )
            ).share()
        )
        self._count = count
        self._filled = 0
        self._read = 0
        self._written = 0
        self._failure = None

    def __len__(self) -> Int:
        return self._count

    def is_empty(self) -> Bool:
        return self._count == 0

    def _identity(
        self,
    ) raises MemoryError -> _BatchIdentity[Self.Q, Self.A, Self.E]:
        return _BatchIdentity(self._table.try_clone(), self._count)

    def _install(mut self, var value: Self.Q) raises MemoryError:
        if self._filled >= self._count:
            raise MemoryError(
                MemoryError.InvalidRange, self._filled + 1, self._count
            )
        self._table._unsafe_mut_pointer()[].install(self._filled, value^)
        self._filled += 1

    def next_request(mut self) -> Optional[Self.Q]:
        """Transfer each input once in group order; no payload copy is made."""
        if self._read >= self._count:
            return None
        var index = self._read
        self._read += 1
        try:
            return self._table._unsafe_mut_pointer()[].take_request(index)
        except error:
            self._failure = error^
            return None

    def push(mut self, var outcome: Exit[Self.A, Self.E]) raises MemoryError:
        """Transfer one ordered result; a refused append invalidates publication.
        """
        if self._failure:
            raise self._failure.value().copy()
        if self._written >= self._count:
            var error = MemoryError(
                MemoryError.CapacityExceeded, self._written + 1, self._count
            )
            self._failure = error.copy()
            raise error^
        try:
            self._table._unsafe_mut_pointer()[].put(self._written, outcome^)
        except error:
            self._failure = error.copy()
            raise error^
        self._written += 1

    def _finish(
        deinit self,
    ) -> Exit[
        PreparedResolvedBatch[Self.A, Self.E], RequestResolverError[Self.E]
    ]:
        comptime Error = RequestResolverError[Self.E]
        if self._failure:
            return Exit[PreparedResolvedBatch[Self.A, Self.E], Error].failure(
                FailureReason[Error].expected(
                    Error.memory(self._failure.take())
                )
            )
        if self._written != self._count:
            return Exit[PreparedResolvedBatch[Self.A, Self.E], Error].failure(
                FailureReason[Error].expected(
                    Error.cardinality_mismatch(self._count, self._written)
                )
            )
        var table = self._table._unsafe_mut_pointer()
        if not table[].mapped:
            return Exit[PreparedResolvedBatch[Self.A, Self.E], Error].failure(
                FailureReason[Error].expected(
                    Error.memory(MemoryError(MemoryError.MissingRuntimeStorage))
                )
            )
        if not table[].verify_outcomes():
            return Exit[PreparedResolvedBatch[Self.A, Self.E], Error].failure(
                FailureReason[Error].expected(
                    Error.memory(MemoryError(MemoryError.MissingRuntimeStorage))
                )
            )
        var available = table[].take_mapped()
        var result = available.take()
        for index in range(self._count):
            var mapped = table[].map_position(index)
            try:
                result.append(mapped^)
            except error:
                return Exit[
                    PreparedResolvedBatch[Self.A, Self.E], Error
                ].failure(FailureReason[Error].expected(Error.memory(error^)))
        _ = self._table
        return Exit[PreparedResolvedBatch[Self.A, Self.E], Error].success(
            PreparedResolvedBatch(result^)
        )


struct _BatchIdentity[
    Q: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](Movable):
    """Retained identity; inspected only after the accepted loader has settled.

    This owner does not expose table mutation while its unique writer runs.
    """

    var _table: SharedSlot[_Table[Self.Q, Self.A, Self.E]]
    var _count: Int

    def __init__(
        out self,
        var table: SharedSlot[_Table[Self.Q, Self.A, Self.E]],
        count: Int,
    ):
        self._table = table^
        self._count = count

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._table.try_clone(), self._count)

    def accepts(
        self, writer: PreparedRequestBatch[Self.Q, Self.A, Self.E]
    ) -> Bool:
        return (
            self._count == writer._count
            and self._table._unsafe_mut_pointer()
            == writer._table._unsafe_mut_pointer()
        )

    def finish(
        deinit self, var writer: PreparedRequestBatch[Self.Q, Self.A, Self.E]
    ) -> Exit[
        PreparedResolvedBatch[Self.A, Self.E], RequestResolverError[Self.E]
    ]:
        if not self.accepts(writer):
            return Exit[
                PreparedResolvedBatch[Self.A, Self.E],
                RequestResolverError[Self.E],
            ].failure(
                FailureReason[RequestResolverError[Self.E]].expected(
                    RequestResolverError[Self.E].memory(
                        MemoryError(MemoryError.InvalidRange)
                    )
                )
            )
        return writer^._finish()

    def map_batch_failure(
        deinit self, var reason: FailureReason[RequestResolverError[Self.E]]
    ) -> Exit[
        PreparedResolvedBatch[Self.A, Self.E], RequestResolverError[Self.E]
    ]:
        var result = self._table._unsafe_mut_pointer()[].map_batch_failure(
            reason^
        )
        _ = self._table
        return result^

    def map_retained_failure(
        mut self, var reason: FailureReason[RequestResolverError[Self.E]]
    ) -> Exit[
        PreparedResolvedBatch[Self.A, Self.E], RequestResolverError[Self.E]
    ]:
        var result = self._table._unsafe_mut_pointer()[].map_batch_failure(
            reason^
        )
        _ = self._table
        return result^

    def map_failure_for_task(
        mut self, var reason: FailureReason[RequestResolverError[Self.E]]
    ) -> Exit[
        Tuple[
            PreparedResolvedBatch[Self.A, Self.E],
            FailureReason[RequestResolverError[Self.E]],
        ],
        RequestResolverError[Self.E],
    ]:
        var result = self._table._unsafe_mut_pointer()[].map_failure_for_task(
            reason^
        )
        _ = self._table
        return result^

    def _unsafe_install_admitted(mut self, index: Int, var value: Self.Q):
        self._table._unsafe_mut_pointer()[]._unsafe_install_admitted(
            index, value^
        )
        _ = self._table

    def map_source_failure(
        mut self, var reason: FailureReason[Self.E]
    ) -> FailureReason[RequestResolverError[Self.E]]:
        var result = self._table._unsafe_mut_pointer()[].map_source_failure(
            reason^
        )
        _ = self._table
        return result^
