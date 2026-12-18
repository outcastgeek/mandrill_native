"""Prepared pending-key registry; loader ownership remains outside its gate."""
from std.atomic import Atomic
from std.utils.lock import BlockingSpinLock
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..concurrent.deferred import Deferred
from ..memory.buffer import PreparedValues
from ..memory.storage import (
    PreparedMemory,
    SharedSlot,
    SharedErasedLease,
    MemoryError,
)
from .request import Request, RequestKey, RequestGroup
from ._request_roles import RequestScope, RequestResolverError


struct _GroupSettlement(Movable, UnsafeAuditedCapture):
    var ready: Atomic[Int64]

    def __init__(out self):
        self.ready = Atomic(Int64(0))

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass  # exact inline atomic scalar; no application data


struct _PendingEntry[A: Movable & Deinitable, E: Movable & Deinitable](Movable):
    var key: RequestKey
    var group: RequestGroup
    var completion: Deferred[SharedSlot[Self.A], RequestResolverError[Self.E]]

    var group_index: Atomic[Int64]
    var settlement: Optional[SharedSlot[_GroupSettlement]]

    def __init__(
        out self,
        var key: RequestKey,
        var group: RequestGroup,
        var completion: Deferred[
            SharedSlot[Self.A], RequestResolverError[Self.E]
        ],
    ):
        self.key = key^
        self.group = group^
        self.completion = completion^
        self.group_index = Atomic(Int64(-1))
        self.settlement = None

    def assign_group(
        mut self,
        index: Int,
        var settlement: Optional[SharedSlot[_GroupSettlement]] = None,
    ):
        if settlement:
            self.settlement = settlement.take()
        self.group_index.store(Int64(index))

    def settled(self) -> Bool:
        if self.group_index.load() < 0:
            return True
        return Bool(
            self.settlement
            and self.settlement.value().value().ready.load() != 0
        )


struct _IndexState[A: Movable & Deinitable, E: Movable & Deinitable](Movable):
    var binding: Optional[SharedErasedLease]
    var lock: BlockingSpinLock
    var closed: Bool
    var count: Int
    var scope: RequestScope
    var memory: PreparedMemory
    var entries: PreparedValues[
        Optional[SharedSlot[_PendingEntry[Self.A, Self.E]]]
    ]

    def __init__(
        out self,
        memory: PreparedMemory,
        scope: RequestScope,
        capacity: Int,
        var binding: Optional[SharedErasedLease] = None,
    ) raises MemoryError:
        self.binding = binding^
        self.lock = BlockingSpinLock()
        self.closed = False
        self.count = 0
        self.scope = scope.try_clone()
        self.memory = memory.try_clone()
        self.entries = PreparedValues[
            Optional[SharedSlot[_PendingEntry[Self.A, Self.E]]]
        ](memory, capacity)
        for _ in range(capacity):
            self.entries.append(None)

    def detach(
        mut self, position: Int
    ) -> SharedSlot[_PendingEntry[Self.A, Self.E]]:
        ref entry = self.entries.mutable_span()[position]
        self.count -= 1
        return entry.take()


struct _IndexGuard[
    A: Movable & Deinitable, E: Movable & Deinitable, origin: ImmOrigin
](Movable):
    var state: Pointer[_IndexState[Self.A, Self.E], MutUnsafeUntrackedOrigin]
    var owner: ImmPointer[SharedSlot[_IndexState[Self.A, Self.E]], Self.origin]
    var token: Int

    def __init__(
        out self,
        owner: ImmPointer[SharedSlot[_IndexState[Self.A, Self.E]], Self.origin],
    ):
        self.owner = owner
        self.state = owner[]._unsafe_mut_pointer()
        var marker = 0
        self.token = Int(Pointer(to=marker)) | 1
        self.state[].lock.lock(self.token)

    def __deinit__(deinit self):
        _ = self.state[].lock.unlock(self.token)
        _ = self.owner[].value().count


@fieldwise_init
struct _RequestAdmission[
    Q: Movable & Deinitable, A: Movable & Deinitable, E: Movable & Deinitable
](Movable):
    var entry: SharedSlot[_PendingEntry[Self.A, Self.E]]
    var payload: Optional[Self.Q]
    var fresh: Bool

    def into_parts(
        deinit self,
    ) -> Tuple[
        SharedSlot[_PendingEntry[Self.A, Self.E]], Optional[Self.Q], Bool
    ]:
        return (self.entry^, self.payload^, self.fresh)

    def take_request(mut self) -> Optional[Self.Q]:
        return self.payload.take() if self.payload else None


struct _PendingIndex[A: Movable & Deinitable, E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var _state: SharedSlot[_IndexState[Self.A, Self.E]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        # Entries own typed identities and canonical Deferred exits; no borrowed
        # payload or callback is erased into this counted registry.
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()

    def __init__(
        out self,
        memory: PreparedMemory,
        scope: RequestScope,
        capacity: Int,
        var binding: Optional[SharedErasedLease] = None,
    ) raises MemoryError:
        Self.audit_capture()
        var record = memory.reserve[_IndexState[Self.A, Self.E]]()
        self._state = (
            record
            ^.initialize(
                _IndexState[Self.A, Self.E](memory, scope, capacity, binding^)
            ).share()
        )

    def __init__(
        out self, *, var unsafe_state: SharedSlot[_IndexState[Self.A, Self.E]]
    ):
        self._state = unsafe_state^

    def try_clone(self) raises MemoryError -> Self:
        return Self(unsafe_state=self._state.try_clone())

    def admit_identity(
        self, key: RequestKey, group: RequestGroup, scope: RequestScope
    ) raises RequestResolverError[Self.E] -> _RequestAdmission[
        NoneType, Self.A, Self.E
    ]:
        # Resolver staging retains user Q separately until its metadata claim
        # is released; failure here can retire only immutable identity handles.
        var retained_key: RequestKey
        var retained_group: RequestGroup
        try:
            retained_key = key.try_clone()
            retained_group = group.try_clone()
        except error:
            raise RequestResolverError[Self.E].memory(error^)
        return self.admit(
            Request[NoneType, Self.A, Self.E](
                retained_key^, retained_group^, None
            ),
            scope,
        )

    def admit[
        Q: Movable & Deinitable
    ](
        self, var request: Request[Q, Self.A, Self.E], scope: RequestScope
    ) raises RequestResolverError[Self.E] -> _RequestAdmission[
        Q, Self.A, Self.E
    ]:
        return self._admit(request^, scope, False)

    def admit_retaining_duplicate[
        Q: Movable & Deinitable
    ](
        self, var request: Request[Q, Self.A, Self.E], scope: RequestScope
    ) raises RequestResolverError[Self.E] -> _RequestAdmission[
        Q, Self.A, Self.E
    ]:
        return self._admit(request^, scope, True)

    def _admit[
        Q: Movable & Deinitable
    ](
        self,
        var request: Request[Q, Self.A, Self.E],
        scope: RequestScope,
        retain_duplicate: Bool,
    ) raises RequestResolverError[Self.E] -> _RequestAdmission[
        Q, Self.A, Self.E
    ]:
        require_owned_capture[Q]()
        var key, group, payload = request^.into_parts()
        var gate = _IndexGuard(Pointer(to=self._state))
        var state = gate.state
        if not state[].scope.same(scope):
            raise RequestResolverError[Self.E].wrong_environment()
        if state[].closed:
            raise RequestResolverError[Self.E].closed()
        var vacant = -1
        for position in range(len(state[].entries)):
            ref existing = state[].entries.as_span()[position]
            if not existing:
                if vacant < 0:
                    vacant = position
                continue
            ref entry = existing.value().value()
            if entry.key.equals(key):
                if not entry.group.equals(group):
                    raise RequestResolverError[Self.E].conflicting_group(key^)
                try:
                    var retained = existing.value().try_clone()
                    _ = gate^
                    if retain_duplicate:
                        return _RequestAdmission[Q, Self.A, Self.E](
                            retained^, payload^, False
                        )
                    # Standalone callers retire outside the gate. Resolver
                    # staging retains duplicates until its metadata claim ends.
                    _ = payload^
                    return _RequestAdmission[Q, Self.A, Self.E](
                        retained^, None, False
                    )
                except error:
                    raise RequestResolverError[Self.E].memory(error^)
        if vacant < 0:
            raise RequestResolverError[Self.E].memory(
                MemoryError(
                    MemoryError.NoSlot, state[].count + 1, state[].count
                )
            )
        try:
            var deferred = Deferred[
                SharedSlot[Self.A], RequestResolverError[Self.E]
            ].prepare(state[].memory)
            var record = state[].memory.reserve[_PendingEntry[Self.A, Self.E]]()
            var entry = (
                record
                ^.initialize(_PendingEntry(key^, group^, deferred^)).share()
            )
            var retained = entry.try_clone()
            state[].entries.mutable_span()[vacant] = entry^
            state[].count += 1
            _ = gate^
            return _RequestAdmission[Q, Self.A, Self.E](
                retained^, payload^, True
            )
        except error:
            raise RequestResolverError[Self.E].memory(error^)

    def forget(self, entry: SharedSlot[_PendingEntry[Self.A, Self.E]]) -> Bool:
        var removed: Optional[SharedSlot[_PendingEntry[Self.A, Self.E]]] = None
        var gate = _IndexGuard(Pointer(to=self._state))
        for position in range(len(gate.state[].entries)):
            ref candidate = gate.state[].entries.as_span()[position]
            if (
                candidate
                and candidate.value()._unsafe_mut_pointer()
                == entry._unsafe_mut_pointer()
            ):
                removed = gate.state[].detach(position)
                break
        _ = gate^
        var found = Bool(removed)
        # Deferred and retained A/E retirement can run application destructors.
        _ = removed^
        return found

    def matches_scope(self, scope: RequestScope) -> Bool:
        return self._state.value().scope.same(scope)

    def close(self):
        var gate = _IndexGuard(Pointer(to=self._state))
        gate.state[].closed = True

    def pending(self) -> Int:
        var gate = _IndexGuard(Pointer(to=self._state))
        return gate.state[].count
