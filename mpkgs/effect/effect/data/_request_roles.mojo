"""Prepared scope and failure roles for scoped request resolution."""
from ..memory.storage import (
    PreparedMemory,
    SharedSlot,
    MemoryError,
    SharedErasedLease,
)
from ..core.capture import require_owned_capture, UnsafeAuditedCapture
from ..core.outcome import ErrorMapRefusal, FailureReason
from .request import RequestKey


struct _ScopeToken(Movable):
    def __init__(out self):
        pass


struct RequestScope(Movable, UnsafeAuditedCapture):
    """Process-local, owning R token; never a durable or serialized key."""

    var _token: SharedSlot[_ScopeToken]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, memory: PreparedMemory) raises MemoryError:
        self._token = (
            memory.reserve[_ScopeToken]().initialize(_ScopeToken()).share()
        )

    def __init__(out self, *, var unsafe_token: SharedSlot[_ScopeToken]):
        self._token = unsafe_token^

    def try_clone(self) raises MemoryError -> Self:
        return Self(unsafe_token=self._token.try_clone())

    def same(self, other: Self) -> Bool:
        return (
            self._token._unsafe_mut_pointer()
            == other._token._unsafe_mut_pointer()
        )


trait HasRequestScope(Movable):
    def request_scope(ref self) -> ref[self] RequestScope:
        ...


struct RequestResolverError[E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture, Writable
):
    """Expected request/batch E stays owned once and shared without E:Copyable.
    """

    comptime RequestFailed = 1
    comptime BatchFailed = 2
    comptime ConflictingGroup = 3
    comptime CardinalityMismatch = 4
    comptime WrongEnvironment = 5
    comptime Closed = 6
    comptime Memory = 7
    comptime InputConsumed = 8
    comptime Uncompleted = 9
    var kind: Int
    var expected: Int
    var actual: Int
    var _error: Optional[SharedSlot[Self.E]]
    var _key: Optional[RequestKey]
    var _memory: Optional[MemoryError]
    var _mapping: Optional[SharedSlot[ErrorMapRefusal[Self.E]]]
    var _publication: Optional[SharedSlot[_PublicationFailure[Self.E]]]
    var _source: Optional[SharedErasedLease]
    var _source_reason: Optional[
        def(
            Pointer[UInt8, MutUnsafeUntrackedOrigin]
        ) thin -> Optional[Pointer[UInt8, ImmUnsafeUntrackedOrigin]]
    ]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()

    def __init__(
        out self,
        *,
        kind: Int,
        expected: Int = 0,
        actual: Int = 0,
        var unsafe_error: Optional[SharedSlot[Self.E]] = None,
        var unsafe_key: Optional[RequestKey] = None,
        var unsafe_memory: Optional[MemoryError] = None,
        var unsafe_mapping: Optional[
            SharedSlot[ErrorMapRefusal[Self.E]]
        ] = None,
        var unsafe_publication: Optional[
            SharedSlot[_PublicationFailure[Self.E]]
        ] = None,
        var unsafe_source: Optional[SharedErasedLease] = None,
        unsafe_source_reason: Optional[
            def(
                Pointer[UInt8, MutUnsafeUntrackedOrigin]
            ) thin -> Optional[Pointer[UInt8, ImmUnsafeUntrackedOrigin]]
        ] = None,
    ):
        self.kind = kind
        self.expected = expected
        self.actual = actual
        self._error = unsafe_error^
        self._key = unsafe_key^
        self._memory = unsafe_memory^
        self._mapping = unsafe_mapping^
        self._publication = unsafe_publication^
        self._source = unsafe_source^
        self._source_reason = unsafe_source_reason

    @staticmethod
    def request_failed(var error: SharedSlot[Self.E]) -> Self:
        return Self(kind=Self.RequestFailed, unsafe_error=error^)

    @staticmethod
    def batch_failed(var error: SharedSlot[Self.E]) -> Self:
        return Self(kind=Self.BatchFailed, unsafe_error=error^)

    @staticmethod
    def conflicting_group(var key: RequestKey) -> Self:
        return Self(kind=Self.ConflictingGroup, unsafe_key=key^)

    @staticmethod
    def cardinality_mismatch(expected: Int, actual: Int) -> Self:
        return Self(
            kind=Self.CardinalityMismatch, expected=expected, actual=actual
        )

    @staticmethod
    def memory(var error: MemoryError) -> Self:
        return Self(kind=Self.Memory, unsafe_memory=error^)

    @staticmethod
    def memory_with_mapping(
        var error: MemoryError, var source: SharedSlot[ErrorMapRefusal[Self.E]]
    ) -> Self:
        return Self(
            kind=Self.Memory, unsafe_memory=error^, unsafe_mapping=source^
        )

    @staticmethod
    def memory_with_publication(
        var error: MemoryError,
        var source: SharedSlot[_PublicationFailure[Self.E]],
    ) -> Self:
        return Self(
            kind=Self.Memory, unsafe_memory=error^, unsafe_publication=source^
        )

    @staticmethod
    def _memory_with_source(
        var error: MemoryError,
        var source: SharedErasedLease,
        reason: def(Pointer[UInt8, MutUnsafeUntrackedOrigin]) thin -> Optional[
            Pointer[UInt8, ImmUnsafeUntrackedOrigin]
        ],
    ) -> Self:
        # Internal constructor-paired diagnostic. Source's typed initializer
        # checks all A/E captures; reason only borrows its immutable canonical
        # failure while the owning error remains alive.
        return Self(
            kind=Self.Memory,
            unsafe_memory=error^,
            unsafe_source=source^,
            unsafe_source_reason=reason,
        )

    @staticmethod
    def wrong_environment() -> Self:
        return Self(kind=Self.WrongEnvironment)

    @staticmethod
    def closed() -> Self:
        return Self(kind=Self.Closed)

    @staticmethod
    def input_consumed() -> Self:
        return Self(kind=Self.InputConsumed)

    @staticmethod
    def uncompleted() -> Self:
        return Self(kind=Self.Uncompleted)

    def try_clone(self) raises MemoryError -> Self:
        var error: Optional[SharedSlot[Self.E]] = None
        var key: Optional[RequestKey] = None
        var refusal: Optional[MemoryError] = None
        var mapping: Optional[SharedSlot[ErrorMapRefusal[Self.E]]] = None
        var publication: Optional[
            SharedSlot[_PublicationFailure[Self.E]]
        ] = None
        var source: Optional[SharedErasedLease] = None
        if self._error:
            error = self._error.value().try_clone()
        if self._key:
            key = self._key.value().try_clone()
        if self._memory:
            refusal = self._memory.value().copy()
        if self._mapping:
            mapping = self._mapping.value().try_clone()
        if self._publication:
            publication = self._publication.value().try_clone()
        if self._source:
            source = self._source.value().try_clone()
        return Self(
            kind=self.kind,
            expected=self.expected,
            actual=self.actual,
            unsafe_error=error^,
            unsafe_key=key^,
            unsafe_memory=refusal^,
            unsafe_mapping=mapping^,
            unsafe_publication=publication^,
            unsafe_source=source^,
            unsafe_source_reason=self._source_reason,
        )

    def clone(self) -> Self:
        try:
            return self.try_clone()
        except refusal:
            return Self.memory(refusal^)

    def with_error[
        V: Movable, Inspect: def(Self.E) -> V
    ](self, inspect: Inspect) -> Optional[V]:
        if self._error:
            return inspect(self._error.value().value())
        return None

    def with_key[
        V: Movable, Inspect: def(RequestKey) -> V
    ](self, inspect: Inspect) -> Optional[V]:
        if self._key:
            return inspect(self._key.value())
        return None

    def memory_error(self) -> Optional[MemoryError]:
        if self._memory:
            return self._memory.value().copy()
        return None

    def write_to(self, mut writer: Some[Writer]):
        match self.kind:
            case Self.RequestFailed:
                writer.write("RequestFailed")
            case Self.BatchFailed:
                writer.write("BatchFailed")
            case Self.ConflictingGroup:
                writer.write("ConflictingGroup")
            case Self.CardinalityMismatch:
                writer.write(
                    "CardinalityMismatch { expected: ",
                    self.expected,
                    ", actual: ",
                    self.actual,
                    " }",
                )
            case Self.WrongEnvironment:
                writer.write("WrongEnvironment")
            case Self.Closed:
                writer.write("Closed")
            case Self.Memory:
                if case .some(ref error) = self._memory:
                    writer.write("Memory(", error, ")")
                else:
                    writer.write("Memory")
            case Self.InputConsumed:
                writer.write("InputConsumed")
            case Self.Uncompleted:
                writer.write("Uncompleted")
            case _:
                writer.write("RequestResolverError(", self.kind, ")")

    def with_mapping_refusal[
        V: Movable, Inspect: def(ErrorMapRefusal[Self.E]) -> V
    ](self, inspect: Inspect) -> Optional[V]:
        if self._mapping:
            return inspect(self._mapping.value().value())
        return None

    def with_publication_refusal[
        V: Movable, Inspect: def(FailureReason[Self]) -> V
    ](self, inspect: Inspect) -> Optional[V]:
        if self._publication and self._publication.value().value().reason:
            return inspect(self._publication.value().value().reason.value())
        if self._source and self._source_reason:
            var pointer = self._source_reason.value()(
                self._source.value()._unsafe_data()
            )
            if pointer:
                var result = inspect(
                    pointer.value().unsafe_bitcast[FailureReason[Self]]()[]
                )
                _ = self._source
                return result^
        return None


struct _PublicationFailure[E: Movable & Deinitable](Movable):
    """One preheld canonical report; observation aliases precede loader work."""

    var reason: Optional[FailureReason[RequestResolverError[Self.E]]]

    def __init__(out self):
        self.reason = None

    def install(
        mut self, var reason: FailureReason[RequestResolverError[Self.E]]
    ) -> Optional[FailureReason[RequestResolverError[Self.E]]]:
        if self.reason:
            return reason^
        self.reason = reason^
        return None
