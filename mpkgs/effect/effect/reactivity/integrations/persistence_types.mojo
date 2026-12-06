"""Acknowledged persistence results and exact retained failure causes."""
from std.utils import Variant
from ..hydration.types import HydrationError, HydrationImportOutcome
from ...encoding.bytes import SharedPreparedBytes
from ...core.outcome import Outcome
from ...memory.storage import MemoryError
from ...persistence.types import StoreRevision
from ...time.duration import UtcMillis


@fieldwise_init
struct _Hydration(Movable):
    var error: HydrationError


@fieldwise_init
struct _Read[B: Movable & Deinitable](Movable):
    var error: Self.B


@fieldwise_init
struct _Uncertain[B: Movable & Deinitable](Movable):
    var key: Outcome[SharedPreparedBytes, MemoryError]
    var source: Self.B


@fieldwise_init
struct _Consumed(Movable):
    pass


struct PersistedAtomError[B: Movable & Deinitable](Movable):
    comptime Hydration = 1
    comptime Read = 2
    comptime UncertainWrite = 3
    comptime InputConsumed = 4
    var _arm: Variant[_Hydration, _Read[Self.B], _Uncertain[Self.B], _Consumed]

    def __init__(
        out self,
        var arm: Variant[
            _Hydration, _Read[Self.B], _Uncertain[Self.B], _Consumed
        ],
    ):
        self._arm = arm^

    @staticmethod
    def hydration(var error: HydrationError) -> Self:
        return Self(_Hydration(error^))

    @staticmethod
    def read(var error: Self.B) -> Self:
        return Self(_Read[Self.B](error^))

    @staticmethod
    def uncertain_write(
        var key: SharedPreparedBytes, var source: Self.B
    ) -> Self:
        return Self(
            _Uncertain[Self.B](
                Outcome[SharedPreparedBytes, MemoryError].success(key^), source^
            )
        )

    @staticmethod
    def uncertain_write_key_refused(
        error: MemoryError, var source: Self.B
    ) -> Self:
        """Checked-retention adaptation: preserve both the write cause and refusal.
        """
        return Self(
            _Uncertain[Self.B](
                Outcome[SharedPreparedBytes, MemoryError].failure(error.copy()),
                source^,
            )
        )

    @staticmethod
    def input_consumed() -> Self:
        return Self(_Consumed())

    def kind(self) -> Int:
        if self._arm.isa[_Hydration]():
            return Self.Hydration
        if self._arm.isa[_Read[Self.B]]():
            return Self.Read
        if self._arm.isa[_Uncertain[Self.B]]():
            return Self.UncertainWrite
        return Self.InputConsumed

    def hydration_error(ref self) -> ref[self] HydrationError:
        ref error = self._arm[_Hydration].error
        return Pointer[HydrationError, origin_of(self)](
            unsafe_from_address=Int(Pointer(to=error))
        )[]

    def read_error(ref self) -> ref[self] Self.B:
        ref error = self._arm[_Read[Self.B]].error
        return Pointer[Self.B, origin_of(self)](
            unsafe_from_address=Int(Pointer(to=error))
        )[]

    def uncertain_source(ref self) -> ref[self] Self.B:
        ref source = self._arm[_Uncertain[Self.B]].source
        return Pointer[Self.B, origin_of(self)](
            unsafe_from_address=Int(Pointer(to=source))
        )[]

    def uncertain_key(
        ref self,
    ) -> ref[self] Outcome[SharedPreparedBytes, MemoryError]:
        ref key = self._arm[_Uncertain[Self.B]].key
        return Pointer[
            Outcome[SharedPreparedBytes, MemoryError], origin_of(self)
        ](unsafe_from_address=Int(Pointer(to=key)))[]


@fieldwise_init
struct _Missing(Movable):
    pass


@fieldwise_init
struct _Expired(Movable):
    var store_revision: StoreRevision
    var expires_at: UtcMillis


@fieldwise_init
struct _Imported(Movable):
    var store_revision: StoreRevision
    var source: HydrationImportOutcome


struct PersistedAtomLoad(Movable):
    comptime Missing = 1
    comptime Expired = 2
    comptime Imported = 3
    var _arm: Variant[_Missing, _Expired, _Imported]

    def __init__(out self, var arm: Variant[_Missing, _Expired, _Imported]):
        self._arm = arm^

    @staticmethod
    def missing() -> Self:
        return Self(_Missing())

    @staticmethod
    def expired(revision: StoreRevision, expires_at: UtcMillis) -> Self:
        return Self(_Expired(revision, expires_at))

    @staticmethod
    def imported(
        revision: StoreRevision, var source: HydrationImportOutcome
    ) -> Self:
        return Self(_Imported(revision, source^))

    def kind(self) -> Int:
        if self._arm.isa[_Missing]():
            return Self.Missing
        if self._arm.isa[_Expired]():
            return Self.Expired
        return Self.Imported

    def store_revision(self) -> Optional[StoreRevision]:
        if self._arm.isa[_Expired]():
            return self._arm[_Expired].store_revision
        if self._arm.isa[_Imported]():
            return self._arm[_Imported].store_revision
        return None

    def expires_at(self) -> UtcMillis:
        return self._arm[_Expired].expires_at

    def imported_source(ref self) -> ref[self] HydrationImportOutcome:
        ref source = self._arm[_Imported].source
        return Pointer[HydrationImportOutcome, origin_of(self)](
            unsafe_from_address=Int(Pointer(to=source))
        )[]


@fieldwise_init
struct _Written(ImplicitlyCopyable):
    var revision: StoreRevision


@fieldwise_init
struct _Conflict(ImplicitlyCopyable):
    var actual: Optional[StoreRevision]


struct PersistedAtomSave(ImplicitlyCopyable):
    comptime Written = 1
    comptime Conflict = 2
    var _arm: Variant[_Written, _Conflict]

    def __init__(out self, var arm: Variant[_Written, _Conflict]):
        self._arm = arm^

    @staticmethod
    def written(revision: StoreRevision) -> Self:
        return Self(_Written(revision))

    @staticmethod
    def conflict(actual: Optional[StoreRevision]) -> Self:
        return Self(_Conflict(actual.copy()))

    def kind(self) -> Int:
        return Self.Written if self._arm.isa[_Written]() else Self.Conflict

    def revision(self) -> StoreRevision:
        return self._arm[_Written].revision

    def actual(self) -> Optional[StoreRevision]:
        return self._arm[_Conflict].actual.copy()
