"""Expected cache causes preserve the source domain, backend and clock roles."""
from std.utils import Variant
from ...data.primary_key import KeyError
from ...schema.issue import SchemaIssue
from ...time.duration import TimeError
from ...concurrent.semaphore import SemaphoreError
from ...core.outcome import Outcome
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...memory.storage import MemoryError
from .identity import PersistedIdentity


@fieldwise_init
struct _Domain[E: Movable & Deinitable](Movable):
    var error: Self.E


@fieldwise_init
struct _Encode(Movable):
    var issue: SchemaIssue


@fieldwise_init
struct _Decode(Movable):
    var issue: SchemaIssue


@fieldwise_init
struct _Clock[C: Movable & Deinitable](Movable):
    var error: Self.C


@fieldwise_init
struct _Read[B: Movable & Deinitable](Movable):
    var error: Self.B


@fieldwise_init
struct _Uncertain[B: Movable & Deinitable, removal: Bool](Movable):
    var key: Outcome[PersistedIdentity, MemoryError]
    var source: Self.B


@fieldwise_init
struct _Tag[code: Int](ImplicitlyCopyable):
    pass


struct PersistedCacheError[
    E: Movable & Deinitable,
    Backend: Movable & Deinitable,
    Clock: Movable & Deinitable,
](Movable, UnsafeAuditedCapture):
    comptime Domain = 1
    comptime Identity = 2
    comptime Encode = 3
    comptime Decode = 4
    comptime VersionMismatch = 5
    comptime UnsupportedStoredOutcome = 6
    comptime Time = 7
    comptime ClockFailure = 8
    comptime Coordination = 9
    comptime Read = 10
    comptime UncertainWrite = 11
    comptime UncertainRemoval = 12
    comptime InputConsumed = 13
    comptime Arm = Variant[
        _Domain[Self.E],
        KeyError,
        _Encode,
        _Decode,
        _Tag[5],
        _Tag[6],
        TimeError,
        _Clock[Self.Clock],
        SemaphoreError,
        _Read[Self.Backend],
        _Uncertain[Self.Backend, False],
        _Uncertain[Self.Backend, True],
        _Tag[13],
    ]
    var _arm: Self.Arm

    def __init__(out self, var arm: Self.Arm):
        self._arm = arm^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()
        require_owned_capture[Self.Backend]()
        require_owned_capture[Self.Clock]()

    @staticmethod
    def domain(var error: Self.E) -> Self:
        return Self(_Domain(error^))

    @staticmethod
    def identity(error: KeyError) -> Self:
        return Self(error.copy())

    @staticmethod
    def encode(var issue: SchemaIssue) -> Self:
        return Self(_Encode(issue^))

    @staticmethod
    def decode(var issue: SchemaIssue) -> Self:
        return Self(_Decode(issue^))

    @staticmethod
    def version_mismatch() -> Self:
        return Self(_Tag[5]())

    @staticmethod
    def unsupported_stored_outcome() -> Self:
        return Self(_Tag[6]())

    @staticmethod
    def time(error: TimeError) -> Self:
        return Self(error)

    @staticmethod
    def clock(var error: Self.Clock) -> Self:
        return Self(_Clock(error^))

    @staticmethod
    def coordination(error: SemaphoreError) -> Self:
        return Self(error.copy())

    @staticmethod
    def read(var error: Self.Backend) -> Self:
        return Self(_Read(error^))

    @staticmethod
    def uncertain_write(
        var key: Outcome[PersistedIdentity, MemoryError],
        var error: Self.Backend,
    ) -> Self:
        return Self(_Uncertain[Self.Backend, False](key^, error^))

    @staticmethod
    def uncertain_removal(
        var key: Outcome[PersistedIdentity, MemoryError],
        var error: Self.Backend,
    ) -> Self:
        return Self(_Uncertain[Self.Backend, True](key^, error^))

    @staticmethod
    def input_consumed() -> Self:
        return Self(_Tag[13]())

    def kind(self) -> Int:
        if self._arm.isa[_Domain[Self.E]]():
            return Self.Domain
        if self._arm.isa[KeyError]():
            return Self.Identity
        if self._arm.isa[_Encode]():
            return Self.Encode
        if self._arm.isa[_Decode]():
            return Self.Decode
        if self._arm.isa[_Tag[5]]():
            return Self.VersionMismatch
        if self._arm.isa[_Tag[6]]():
            return Self.UnsupportedStoredOutcome
        if self._arm.isa[TimeError]():
            return Self.Time
        if self._arm.isa[_Clock[Self.Clock]]():
            return Self.ClockFailure
        if self._arm.isa[SemaphoreError]():
            return Self.Coordination
        if self._arm.isa[_Read[Self.Backend]]():
            return Self.Read
        if self._arm.isa[_Uncertain[Self.Backend, False]]():
            return Self.UncertainWrite
        if self._arm.isa[_Uncertain[Self.Backend, True]]():
            return Self.UncertainRemoval
        return Self.InputConsumed

    def into_parts(deinit self) -> Self.Arm:
        return self._arm^
