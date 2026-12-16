"""Typed stored terminal outcomes over the environment-selected provider."""
from std.utils import Variant
from .types import (
    StoreRevision,
    StoreRead,
    StoreResponse,
    StoreRequest,
    StoredValue,
    CompareExchange,
    CompareExchangeRequest,
)
from .store import HasKeyValueStore, ConditionalKeyValueStore
from ..schema.variants.outcome_values import StoredOutcome
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..memory.storage import MemoryError, SharedSlot, PreparedMemory
from ..core.computation import Effect, EffectConstruction, Exit, HasMemory
from ..core.outcome import Outcome, FailureReason, Refusal
from ..data.primary_key import KeyDomain
from ..time.duration import UtcMillis


@fieldwise_init
struct _Missing(ImplicitlyCopyable):
    pass


@fieldwise_init
struct _Expired(ImplicitlyCopyable):
    var revision: StoreRevision
    var expires_at: UtcMillis


@fieldwise_init
struct _Found[A: Movable & Deinitable, E: Movable & Deinitable](Movable):
    var revision: StoreRevision
    var outcome: StoredOutcome[Self.A, Self.E]

    def into_parts(
        deinit self,
    ) -> Tuple[StoreRevision, StoredOutcome[Self.A, Self.E]]:
        return self.revision, self.outcome^


struct StoredLookup[A: Movable & Deinitable, E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    comptime Arm = Variant[_Missing, _Expired, _Found[Self.A, Self.E]]
    var _arm: Self.Arm

    def __init__(out self, var arm: Self.Arm):
        self._arm = arm^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()

    @staticmethod
    def missing() -> Self:
        return Self(_Missing())

    @staticmethod
    def expired(revision: StoreRevision, expires_at: UtcMillis) -> Self:
        return Self(_Expired(revision, expires_at))

    @staticmethod
    def found(
        revision: StoreRevision, var outcome: StoredOutcome[Self.A, Self.E]
    ) -> Self:
        return Self(_Found[Self.A, Self.E](revision, outcome^))

    def is_missing(self) -> Bool:
        return self._arm.isa[_Missing]()

    def is_expired(self) -> Bool:
        return self._arm.isa[_Expired]()

    def is_found(self) -> Bool:
        return self._arm.isa[_Found[Self.A, Self.E]]()

    def expired_metadata(self) -> Optional[Tuple[StoreRevision, UtcMillis]]:
        if not self.is_expired():
            return None
        ref value = self._arm[_Expired]
        return Tuple(value.revision, value.expires_at)

    def take_found(
        deinit self,
    ) raises Self -> Tuple[StoreRevision, StoredOutcome[Self.A, Self.E]]:
        if not self.is_found():
            raise self^
        return self._arm^.unwrap[_Found[Self.A, Self.E]]().into_parts()


from .persistable import Persistable, PersistedRecordError, _Codec
from .types import PersistenceError, PersistenceMutation
from .store_access import (
    StoreAccess,
    ConditionalStoreAccess,
    OrdinaryStoreAccess,
    store_request_with_capture as store_request_with_access,
)
from .keys import copy_store_bytes
from ..encoding.bytes import SharedPreparedBytes
from ..schema.issue import SchemaIssue, SchemaIssueKind


def _refused[
    A: Movable & Deinitable, B: Movable & Deinitable
](var error: MemoryError) -> Exit[A, PersistenceError[B]]:
    return .failure(
        FailureReason[PersistenceError[B]].refused(Refusal.from_memory(error))
    )


def decode_entry[
    I: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    D: KeyDomain,
    B: Movable & Deinitable,
](
    definition: Persistable[I, A, E, D], var read: StoreRead
) raises PersistenceError[B] -> StoredLookup[A, E]:
    if read.is_missing():
        return .missing()
    ref entry = read.entry.value()
    if entry.revision.value() == 0:
        raise PersistenceError[B].corrupt(
            SchemaIssue(SchemaIssueKind.invalid_definition)
        )
    if read.is_expired():
        if not entry.value.expires_at:
            raise PersistenceError[B].corrupt(
                SchemaIssue(SchemaIssueKind.invalid_definition)
            )
        return .expired(entry.revision, entry.value.expires_at.value())
    var outcome: StoredOutcome[A, E]
    try:
        outcome = definition.decode(entry.value.bytes.as_span())
    except error:
        if error.is_version_mismatch():
            raise PersistenceError[B].version_mismatch()
        var arm = error^.into_parts()
        raise PersistenceError[B].corrupt(arm^.unwrap[_Codec]().take())
    return .found(entry.revision, outcome^)


@fieldwise_init
struct _Read[
    Access: StoreAccess,
    I: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    D: KeyDomain,
    R: HasMemory,
    F: def() -> I,
](Movable):
    comptime Error = PersistenceError[Self.Access.Store.Error]
    comptime Lookup = StoredLookup[Self.A, Self.E]
    var definition: Persistable[Self.I, Self.A, Self.E, Self.D]
    var construction: EffectConstruction[Self.Error, Self.R]
    var factory: Self.F
    var now: UtcMillis

    @staticmethod
    def key(
        state: SharedSlot[Self], mut env: Self.R
    ) -> Exit[SharedPreparedBytes, Self.Error]:
        ref data = state.value()
        var input = data.factory()
        var key: type_of(data.definition.key(input))
        try:
            key = data.definition.key(input)
        except error:
            return _key_failure[SharedPreparedBytes, Self.Access.Store.Error](
                error^
            )
        try:
            return .success(
                copy_store_bytes(key.as_bytes(), data.construction.memory())
            )
        except error:
            return _refused[SharedPreparedBytes, Self.Access.Store.Error](
                error^
            )

    @staticmethod
    def backend(
        unit: NoneType, var error: Self.Access.Store.Error
    ) -> Self.Error:
        return .backend(error^)

    @staticmethod
    def get(
        state: SharedSlot[Self], var key: SharedPreparedBytes, mut env: Self.R
    ) -> Effect[Self.Lookup, Self.Error, Self.R]:
        ref data = state.value()
        var request = StoreRequest.get(key^, data.now)
        var response = store_request_with_access[
            Self.Access, NoneType, Self.Error, Self.R, Self.backend
        ](data.construction, request^, None)
        try:
            return response^.flat_map_with_storage[
                SharedSlot[Self], Self.Lookup, Self.decode
            ](data.construction, state.try_clone())
        except error:
            return .construction_refused(data.construction, error^)

    @staticmethod
    def decode(
        state: SharedSlot[Self],
        var response: StoreResponse[Self.Access.Store.Error],
        mut env: Self.R,
    ) -> Effect[Self.Lookup, Self.Error, Self.R]:
        ref data = state.value()
        try:
            return .from_result_once_with_storage(
                data.construction,
                .success(
                    decode_entry[
                        Self.I, Self.A, Self.E, Self.D, Self.Access.Store.Error
                    ](data.definition, response.read.take())
                ),
            )
        except error:
            return .from_result_once_with_storage(
                data.construction, .failure(error^)
            )


def read_with_access[
    Access: StoreAccess,
    R: HasMemory,
    I: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    D: KeyDomain,
    F: def() -> I,
](
    construction: EffectConstruction[PersistenceError[Access.Store.Error], R],
    definition: Persistable[I, A, E, D],
    var input: F,
    now: UtcMillis,
) -> Effect[StoredLookup[A, E], PersistenceError[Access.Store.Error], R]:
    comptime State = _Read[Access, I, A, E, D, R, F]
    require_owned_capture[F]()
    try:
        var state = (
            construction.memory()
            .reserve[State]()
            .initialize(
                State(
                    definition.try_clone(),
                    construction.try_clone(),
                    input^,
                    now,
                )
            )
            .share()
        )
        var key = Effect[
            SharedPreparedBytes, State.Error, R
        ].leaf_reason_with_storage[SharedSlot[State], State.key](
            construction, state.try_clone()
        )
        return key^.flat_map_with_storage[
            SharedSlot[State], State.Lookup, State.get
        ](construction, state^)
    except error:
        return .construction_refused(construction, error^)


@fieldwise_init
struct _MutationContext[Access: StoreAccess, R: HasMemory](Movable):
    var construction: EffectConstruction[
        PersistenceError[Self.Access.Store.Error], Self.R
    ]
    var key: SharedPreparedBytes
    var operation: PersistenceMutation

    @staticmethod
    def uncertain(
        context: SharedSlot[Self], var error: Self.Access.Store.Error
    ) -> PersistenceError[Self.Access.Store.Error]:
        var key: Outcome[SharedPreparedBytes, MemoryError]
        try:
            key = .success(context.value().key.try_clone())
        except refused:
            key = .failure(refused^)
        return .uncertain(context.value().operation, key^, error^)

    @staticmethod
    def invalid(
        context: SharedSlot[Self],
    ) -> PersistenceError[Self.Access.Store.Error]:
        var key: Outcome[SharedPreparedBytes, MemoryError]
        try:
            key = .success(context.value().key.try_clone())
        except refused:
            key = .failure(refused^)
        return .invalid_acknowledgement(context.value().operation, key^)

    @staticmethod
    def removed(
        context: SharedSlot[Self],
        var response: StoreResponse[Self.Access.Store.Error],
        mut env: Self.R,
    ) -> Effect[Bool, PersistenceError[Self.Access.Store.Error], Self.R]:
        return .from_result_once_with_storage(
            context.value().construction, .success(Bool(response.removed))
        )

    @staticmethod
    def written(
        context: SharedSlot[Self],
        var response: StoreResponse[Self.Access.Store.Error],
        mut env: Self.R,
    ) -> Effect[
        StoreRevision, PersistenceError[Self.Access.Store.Error], Self.R
    ]:
        if not response.revision or response.revision.value().value() == 0:
            return .from_result_once_with_storage(
                context.value().construction, .failure(Self.invalid(context))
            )
        return .from_result_once_with_storage(
            context.value().construction, .success(response.revision.value())
        )

    @staticmethod
    def exchanged(
        context: SharedSlot[Self],
        var response: StoreResponse[Self.Access.Store.Error],
        mut env: Self.R,
    ) -> Effect[
        CompareExchange, PersistenceError[Self.Access.Store.Error], Self.R
    ]:
        var result = response.conditional.take()
        if result.written and (
            not result.revision or result.revision.value().value() == 0
        ):
            return .from_result_once_with_storage(
                context.value().construction, .failure(Self.invalid(context))
            )
        return .from_result_once_with_storage(
            context.value().construction, .success(result^)
        )


__extension _Read:
    @staticmethod
    def remove(
        state: SharedSlot[Self], var key: SharedPreparedBytes, mut env: Self.R
    ) -> Effect[Bool, Self.Error, Self.R]:
        ref data = state.value()
        comptime Mutation = _MutationContext[Self.Access, Self.R]
        try:
            var context = (
                data.construction.memory()
                .reserve[Mutation]()
                .initialize(
                    Mutation(
                        data.construction.try_clone(),
                        key.try_clone(),
                        PersistenceMutation.remove(),
                    )
                )
                .share()
            )
            var response = store_request_with_access[
                Self.Access,
                SharedSlot[Mutation],
                Self.Error,
                Self.R,
                Mutation.uncertain,
            ](data.construction, StoreRequest.remove(key^), context.try_clone())
            return response^.flat_map_with_storage[
                SharedSlot[Mutation], Bool, Mutation.removed
            ](data.construction, context^)
        except error:
            return .construction_refused(data.construction, error^)


def remove_with_access[
    Access: StoreAccess,
    R: HasMemory,
    I: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    D: KeyDomain,
    F: def() -> I,
](
    construction: EffectConstruction[PersistenceError[Access.Store.Error], R],
    definition: Persistable[I, A, E, D],
    var input: F,
) -> Effect[Bool, PersistenceError[Access.Store.Error], R]:
    comptime State = _Read[Access, I, A, E, D, R, F]
    require_owned_capture[F]()
    try:
        var state = (
            construction.memory()
            .reserve[State]()
            .initialize(
                State(
                    definition.try_clone(),
                    construction.try_clone(),
                    input^,
                    UtcMillis(0),
                )
            )
            .share()
        )
        var key = Effect[
            SharedPreparedBytes, State.Error, R
        ].leaf_reason_with_storage[SharedSlot[State], State.key](
            construction, state.try_clone()
        )
        return key^.flat_map_with_storage[
            SharedSlot[State], Bool, State.remove
        ](construction, state^)
    except error:
        return .construction_refused(construction, error^)


@fieldwise_init
struct _Write[
    Access: StoreAccess,
    I: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    D: KeyDomain,
    R: HasMemory,
    F: def() -> I,
    O: def() -> StoredOutcome[A, E],
](Movable):
    comptime Error = PersistenceError[Self.Access.Store.Error]
    var definition: Persistable[Self.I, Self.A, Self.E, Self.D]
    var construction: EffectConstruction[Self.Error, Self.R]
    var input: Self.F
    var outcome: Self.O
    var expires_at: Optional[UtcMillis]

    @staticmethod
    def prepare(
        state: SharedSlot[Self], mut env: Self.R
    ) -> Exit[Tuple[SharedPreparedBytes, StoredValue], Self.Error]:
        ref data = state.value()
        var input = data.input()
        var key: type_of(data.definition.key(input))
        try:
            key = data.definition.key(input)
        except error:
            return _key_failure[
                Tuple[SharedPreparedBytes, StoredValue], Self.Access.Store.Error
            ](error^)
        var outcome = data.outcome()
        var bytes: type_of(data.definition.encode(outcome))
        try:
            bytes = data.definition.encode(outcome)
        except issue:
            return .failure(
                FailureReason[Self.Error].expected(Self.Error.codec(issue^))
            )
        var key_bytes: SharedPreparedBytes
        try:
            key_bytes = copy_store_bytes(
                key.as_bytes(), data.construction.memory()
            )
        except error:
            return _refused[
                Tuple[SharedPreparedBytes, StoredValue], Self.Access.Store.Error
            ](error^)
        return .success(
            Tuple(
                key_bytes^, StoredValue(bytes^.into_storage(), data.expires_at)
            )
        )

    @staticmethod
    def put(
        state: SharedSlot[Self],
        var input: Tuple[SharedPreparedBytes, StoredValue],
        mut env: Self.R,
    ) -> Effect[StoreRevision, Self.Error, Self.R]:
        ref data = state.value()
        comptime Mutation = _MutationContext[Self.Access, Self.R]
        var key, value = input^
        try:
            var context = (
                data.construction.memory()
                .reserve[Mutation]()
                .initialize(
                    Mutation(
                        data.construction.try_clone(),
                        key.try_clone(),
                        PersistenceMutation.write(),
                    )
                )
                .share()
            )
            var response = store_request_with_access[
                Self.Access,
                SharedSlot[Mutation],
                Self.Error,
                Self.R,
                Mutation.uncertain,
            ](
                data.construction,
                StoreRequest.put(key^, value^),
                context.try_clone(),
            )
            return response^.flat_map_with_storage[
                SharedSlot[Mutation], StoreRevision, Mutation.written
            ](data.construction, context^)
        except error:
            return .construction_refused(data.construction, error^)


def write_with_access[
    Access: StoreAccess,
    R: HasMemory,
    I: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    D: KeyDomain,
    F: def() -> I,
    O: def() -> StoredOutcome[A, E],
](
    construction: EffectConstruction[PersistenceError[Access.Store.Error], R],
    definition: Persistable[I, A, E, D],
    var input: F,
    var outcome: O,
    expires_at: Optional[UtcMillis],
) -> Effect[StoreRevision, PersistenceError[Access.Store.Error], R]:
    comptime State = _Write[Access, I, A, E, D, R, F, O]
    require_owned_capture[F]()
    require_owned_capture[O]()
    try:
        var state = (
            construction.memory()
            .reserve[State]()
            .initialize(
                State(
                    definition.try_clone(),
                    construction.try_clone(),
                    input^,
                    outcome^,
                    expires_at,
                )
            )
            .share()
        )
        var prepared = Effect[
            Tuple[SharedPreparedBytes, StoredValue], State.Error, R
        ].leaf_reason_with_storage[SharedSlot[State], State.prepare](
            construction, state.try_clone()
        )
        return prepared^.flat_map_with_storage[
            SharedSlot[State], StoreRevision, State.put
        ](construction, state^)
    except error:
        return .construction_refused(construction, error^)


from .store_access import (
    store_compare_exchange_with_capture as store_compare_exchange_with_access,
)


@fieldwise_init
struct _Conditional[Access: ConditionalStoreAccess, R: HasMemory](Movable):
    comptime Error = PersistenceError[Self.Access.Store.Error]

    @staticmethod
    def claim(
        var input: CompareExchangeRequest, mut env: Self.R
    ) -> Exit[CompareExchangeRequest, Self.Error]:
        return .success(input^)

    @staticmethod
    def consumed() -> Self.Error:
        return .codec(SchemaIssue(SchemaIssueKind.input_consumed))

    @staticmethod
    def start(
        context: SharedSlot[_MutationContext[Self.Access, Self.R]],
        var input: CompareExchangeRequest,
        mut env: Self.R,
    ) -> Effect[CompareExchange, Self.Error, Self.R] where conforms_to(
        Self.Access.Store, ConditionalKeyValueStore
    ):
        comptime Mutation = _MutationContext[Self.Access, Self.R]
        ref construction = context.value().construction
        try:
            var response = store_compare_exchange_with_access[
                Self.Access,
                SharedSlot[Mutation],
                Self.Error,
                Self.R,
                Mutation.uncertain,
            ](construction, input^, context.try_clone())
            return response^.flat_map_with_storage[
                SharedSlot[Mutation], CompareExchange, Mutation.exchanged
            ](construction, context.try_clone())
        except error:
            return .construction_refused(construction, error^)


def compare_exchange_with_access[
    Access: ConditionalStoreAccess, R: HasMemory
](
    construction: EffectConstruction[PersistenceError[Access.Store.Error], R],
    var key: SharedPreparedBytes,
    expected: Optional[StoreRevision],
    var replacement: Optional[StoredValue],
) -> Effect[
    CompareExchange, PersistenceError[Access.Store.Error], R
] where conforms_to(
    Access.Store, ConditionalKeyValueStore
):
    comptime State = _Conditional[Access, R]
    comptime Mutation = _MutationContext[Access, R]
    try:
        var context = (
            construction.memory()
            .reserve[Mutation]()
            .initialize(
                Mutation(
                    construction.try_clone(),
                    key.try_clone(),
                    PersistenceMutation.compare_exchange(),
                )
            )
            .share()
        )
        var input = CompareExchangeRequest(key^, expected, replacement^)
        var claim = Effect[
            CompareExchangeRequest, State.Error, R
        ].once_reason_with_storage[
            CompareExchangeRequest, State.claim, State.consumed
        ](
            construction, input^
        )
        return claim^.flat_map_with_storage[
            SharedSlot[Mutation], CompareExchange, State.start
        ](construction, context^)
    except error:
        return .construction_refused(construction, error^)


from ..data.primary_key import PreparedKeyError


def _key_failure[
    Value: Movable & Deinitable, B: Movable & Deinitable
](var error: PreparedKeyError) -> Exit[Value, PersistenceError[B]]:
    if error.memory:
        return _refused[Value, B](error.memory.take())
    return .failure(
        FailureReason[PersistenceError[B]].expected(
            PersistenceError[B].identity(error.key.value().copy())
        )
    )


from ..memory.buffer import PreparedValues
from ..data.primary_key import KeyError
from ..core.outcome import _Success, _Failure


@fieldwise_init
struct _BatchPlan(Movable):
    var slots: PreparedValues[Outcome[SharedPreparedBytes, KeyError]]
    var valid: PreparedValues[SharedPreparedBytes]

    def into_parts(
        deinit self,
    ) -> Tuple[
        PreparedValues[Outcome[SharedPreparedBytes, KeyError]],
        PreparedValues[SharedPreparedBytes],
    ]:
        return self.slots^, self.valid^


@fieldwise_init
struct _BatchState[
    Access: StoreAccess,
    I: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    D: KeyDomain,
    R: HasMemory,
    F: def() raises MemoryError -> PreparedValues[I],
](Movable):
    comptime Error = PersistenceError[Self.Access.Store.Error]
    comptime Lookup = StoredLookup[Self.A, Self.E]
    comptime Results = PreparedValues[Outcome[Self.Lookup, Self.Error]]
    var definition: Persistable[Self.I, Self.A, Self.E, Self.D]
    var construction: EffectConstruction[Self.Error, Self.R]
    var input: Self.F
    var now: UtcMillis

    @staticmethod
    def prepare(
        state: SharedSlot[Self], mut env: Self.R
    ) -> Exit[_BatchPlan, Self.Error]:
        ref data = state.value()
        var inputs: PreparedValues[Self.I]
        try:
            inputs = data.input()
        except error:
            return _refused[_BatchPlan, Self.Access.Store.Error](error^)
        var slots: PreparedValues[Outcome[SharedPreparedBytes, KeyError]]
        var valid: PreparedValues[SharedPreparedBytes]
        try:
            slots = PreparedValues[Outcome[SharedPreparedBytes, KeyError]](
                data.construction.memory(), len(inputs)
            )
            valid = PreparedValues[SharedPreparedBytes](
                data.construction.memory(), len(inputs)
            )
        except error:
            return _refused[_BatchPlan, Self.Access.Store.Error](error^)
        for index in range(len(inputs)):
            var key: type_of(data.definition.key(inputs._unsafe_at(index)))
            try:
                key = data.definition.key(inputs._unsafe_at(index))
            except error:
                if error.memory:
                    return _refused[_BatchPlan, Self.Access.Store.Error](
                        error.memory.take()
                    )
                try:
                    slots.append(.failure(error.key.value().copy()))
                except error:
                    return _refused[_BatchPlan, Self.Access.Store.Error](error^)
                continue
            try:
                var bytes = copy_store_bytes(
                    key.as_bytes(), data.construction.memory()
                )
                valid.append(bytes.try_clone())
                slots.append(.success(bytes^))
            except error:
                return _refused[_BatchPlan, Self.Access.Store.Error](error^)
        return .success(_BatchPlan(slots^, valid^))

    @staticmethod
    def backend(
        unit: NoneType, var error: Self.Access.Store.Error
    ) -> Self.Error:
        return .backend(error^)

    @staticmethod
    def submit(
        state: SharedSlot[Self], var plan: _BatchPlan, mut env: Self.R
    ) -> Effect[Self.Results, Self.Error, Self.R]:
        ref data = state.value()
        var slots, valid = plan^.into_parts()
        try:
            if len(valid) == 0:
                var results = Self.Results(
                    data.construction.memory(), len(slots)
                )
                for index in range(len(slots)):
                    ref slot = slots._unsafe_at(index)
                    results.append(
                        .failure(
                            Self.Error.identity(
                                slot._arm[_Failure[KeyError]].error.copy()
                            )
                        )
                    )
                return .from_result_once_with_storage(
                    data.construction, .success(results^)
                )
            var held = (
                data.construction.memory()
                .reserve[
                    PreparedValues[Outcome[SharedPreparedBytes, KeyError]]
                ]()
                .initialize(slots^)
                .share()
            )
            var request = StoreRequest.get_many(
                valid^, data.now, data.construction.memory().try_clone()
            )
            var response = store_request_with_access[
                Self.Access, NoneType, Self.Error, Self.R, Self.backend
            ](data.construction, request^, None)
            var capture = Tuple(state.try_clone(), held^)
            return response^.flat_map_with_storage[
                type_of(capture), Self.Results, Self.decode
            ](data.construction, capture^)
        except error:
            return .construction_refused(data.construction, error^)

    @staticmethod
    def decode(
        capture: Tuple[
            SharedSlot[Self],
            SharedSlot[PreparedValues[Outcome[SharedPreparedBytes, KeyError]]],
        ],
        var response: StoreResponse[Self.Access.Store.Error],
        mut env: Self.R,
    ) -> Effect[Self.Results, Self.Error, Self.R]:
        ref data = capture[0].value()
        ref slots = capture[1].value()
        if not response.batch:
            return .from_result_once_with_storage(
                data.construction, .failure(Self.Error.batch_mismatch())
            )
        var records = response.batch.take()
        var decoded: Self.Results
        try:
            decoded = Self.Results(data.construction.memory(), len(slots))
        except error:
            return .construction_refused(data.construction, error^)
        for index in range(len(slots)):
            ref slot = slots._unsafe_at(index)
            var value: Outcome[Self.Lookup, Self.Error]
            if slot.is_failure():
                value = .failure(
                    Self.Error.identity(
                        slot._arm[_Failure[KeyError]].error.copy()
                    )
                )
            else:
                var record = records.pop_front()
                if not record:
                    return .from_result_once_with_storage(
                        data.construction, .failure(Self.Error.batch_mismatch())
                    )
                var key, result = record.take().into_parts()
                if not _equal_bytes(
                    slot._arm[_Success[SharedPreparedBytes]].value, key
                ):
                    return .from_result_once_with_storage(
                        data.construction, .failure(Self.Error.batch_mismatch())
                    )
                var read: StoreRead
                try:
                    read = result^.take()
                except error:
                    value = .failure(Self.Error.backend(error^))
                else:
                    try:
                        value = .success(
                            decode_entry[
                                Self.I,
                                Self.A,
                                Self.E,
                                Self.D,
                                Self.Access.Store.Error,
                            ](data.definition, read^)
                        )
                    except error:
                        value = .failure(error^)
            try:
                decoded.append(value^)
            except error:
                return .construction_refused(data.construction, error^)
        if len(records):
            return .from_result_once_with_storage(
                data.construction, .failure(Self.Error.batch_mismatch())
            )
        return .from_result_once_with_storage(
            data.construction, .success(decoded^)
        )


def _equal_bytes(left: SharedPreparedBytes, right: SharedPreparedBytes) -> Bool:
    if len(left) != len(right):
        return False
    for index in range(len(left)):
        if left.as_span()[index] != right.as_span()[index]:
            return False
    return True


def read_many_with_access[
    Access: StoreAccess,
    R: HasMemory,
    I: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    D: KeyDomain,
    F: def() raises MemoryError -> PreparedValues[I],
](
    construction: EffectConstruction[PersistenceError[Access.Store.Error], R],
    definition: Persistable[I, A, E, D],
    var inputs: F,
    now: UtcMillis,
) -> Effect[
    PreparedValues[
        Outcome[StoredLookup[A, E], PersistenceError[Access.Store.Error]]
    ],
    PersistenceError[Access.Store.Error],
    R,
]:
    comptime State = _BatchState[Access, I, A, E, D, R, F]
    require_owned_capture[F]()
    try:
        var state = (
            construction.memory()
            .reserve[State]()
            .initialize(
                State(
                    definition.try_clone(),
                    construction.try_clone(),
                    inputs^,
                    now,
                )
            )
            .share()
        )
        var plan = Effect[_BatchPlan, State.Error, R].leaf_reason_with_storage[
            SharedSlot[State], State.prepare
        ](construction, state.try_clone())
        return plan^.flat_map_with_storage[
            SharedSlot[State], State.Results, State.submit
        ](construction, state^)
    except error:
        return .construction_refused(construction, error^)


# Public ordinary entrypoints select their existing service in the same R.
# Durable forwarders choose a different static accessor, reusing these bodies.
def read[
    R: HasMemory & HasKeyValueStore,
    I: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    D: KeyDomain,
    F: def() -> I,
](
    construction: EffectConstruction[PersistenceError[R.Store.Error], R],
    definition: Persistable[I, A, E, D],
    var input: F,
    now: UtcMillis,
) -> Effect[StoredLookup[A, E], PersistenceError[R.Store.Error], R]:
    return read_with_access[OrdinaryStoreAccess[R], R, I, A, E, D, F](
        construction, definition, input^, now
    )


def write[
    R: HasMemory & HasKeyValueStore,
    I: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    D: KeyDomain,
    F: def() -> I,
    O: def() -> StoredOutcome[A, E],
](
    construction: EffectConstruction[PersistenceError[R.Store.Error], R],
    definition: Persistable[I, A, E, D],
    var input: F,
    var outcome: O,
    expires_at: Optional[UtcMillis],
) -> Effect[StoreRevision, PersistenceError[R.Store.Error], R]:
    return write_with_access[OrdinaryStoreAccess[R], R, I, A, E, D, F, O](
        construction, definition, input^, outcome^, expires_at
    )


def remove[
    R: HasMemory & HasKeyValueStore,
    I: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    D: KeyDomain,
    F: def() -> I,
](
    construction: EffectConstruction[PersistenceError[R.Store.Error], R],
    definition: Persistable[I, A, E, D],
    var input: F,
) -> Effect[Bool, PersistenceError[R.Store.Error], R]:
    return remove_with_access[OrdinaryStoreAccess[R], R, I, A, E, D, F](
        construction, definition, input^
    )


def read_many[
    R: HasMemory & HasKeyValueStore,
    I: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    D: KeyDomain,
    F: def() raises MemoryError -> PreparedValues[I],
](
    construction: EffectConstruction[PersistenceError[R.Store.Error], R],
    definition: Persistable[I, A, E, D],
    var inputs: F,
    now: UtcMillis,
) -> Effect[
    PreparedValues[
        Outcome[StoredLookup[A, E], PersistenceError[R.Store.Error]]
    ],
    PersistenceError[R.Store.Error],
    R,
]:
    return read_many_with_access[OrdinaryStoreAccess[R], R, I, A, E, D, F](
        construction, definition, inputs^, now
    )


def compare_exchange[
    R: HasMemory & HasKeyValueStore
](
    construction: EffectConstruction[PersistenceError[R.Store.Error], R],
    var key: SharedPreparedBytes,
    expected: Optional[StoreRevision],
    var replacement: Optional[StoredValue],
) -> Effect[
    CompareExchange, PersistenceError[R.Store.Error], R
] where conforms_to(
    R.Store, ConditionalKeyValueStore
):
    return compare_exchange_with_access[OrdinaryStoreAccess[R], R](
        construction, key^, expected, replacement^
    )
