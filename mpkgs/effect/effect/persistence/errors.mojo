"""Closed persistence failures retain the original backend and identity."""
from std.utils import Variant
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..core.outcome import Outcome
from ..data.primary_key import KeyError
from ..schema.issue import SchemaIssue
from ..encoding.bytes import SharedPreparedBytes
from ..memory.storage import MemoryError


@fieldwise_init
struct _Write(ImplicitlyCopyable):
    pass


@fieldwise_init
struct _Remove(ImplicitlyCopyable):
    pass


@fieldwise_init
struct _CompareExchange(ImplicitlyCopyable):
    pass


struct PersistenceMutation(ImplicitlyCopyable, Movable, Writable):
    comptime Case = Variant[_Write, _Remove, _CompareExchange]
    var _code: UInt8

    def __init__(out self, *, var value: Self.Case):
        self._code = UInt8(
            1 if value.isa[_Write]() else (2 if value.isa[_Remove]() else 3)
        )

    @staticmethod
    def write() -> Self:
        return Self(value=Self.Case(_Write()))

    @staticmethod
    def remove() -> Self:
        return Self(value=Self.Case(_Remove()))

    @staticmethod
    def compare_exchange() -> Self:
        return Self(value=Self.Case(_CompareExchange()))

    def code(self) -> Int:
        return Int(self._code)


@fieldwise_init
struct _Identity(Movable):
    var value: KeyError

    def take(deinit self) -> KeyError:
        return self.value^


@fieldwise_init
struct _Codec(Movable):
    var value: SchemaIssue

    def take(deinit self) -> SchemaIssue:
        return self.value^


@fieldwise_init
struct _Backend[B: Movable & Deinitable](Movable):
    var value: Self.B

    def take(deinit self) -> Self.B:
        return self.value^


@fieldwise_init
struct _Unavailable[B: Movable & Deinitable](Movable):
    var value: Self.B

    def take(deinit self) -> Self.B:
        return self.value^


@fieldwise_init
struct _Uncertain[B: Movable & Deinitable](Movable):
    var operation: PersistenceMutation
    var key: Outcome[SharedPreparedBytes, MemoryError]
    var source: Self.B

    def into_parts(
        deinit self,
    ) -> Tuple[
        PersistenceMutation, Outcome[SharedPreparedBytes, MemoryError], Self.B
    ]:
        return self.operation, self.key^, self.source^


@fieldwise_init
struct _VersionMismatch(Movable):
    pass


@fieldwise_init
struct _Corrupt(Movable):
    var value: SchemaIssue

    def take(deinit self) -> SchemaIssue:
        return self.value^


@fieldwise_init
struct _BatchMismatch(Movable):
    pass


@fieldwise_init
struct _InvalidAcknowledgement(Movable):
    var operation: PersistenceMutation
    var key: Outcome[SharedPreparedBytes, MemoryError]

    def into_parts(
        deinit self,
    ) -> Tuple[PersistenceMutation, Outcome[SharedPreparedBytes, MemoryError]]:
        return self.operation, self.key^


struct PersistenceError[B: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    comptime Identity = 1
    comptime Codec = 2
    comptime Backend = 3
    comptime Unavailable = 4
    comptime Uncertain = 5
    comptime VersionMismatch = 6
    comptime Corrupt = 7
    comptime BatchMismatch = 8
    comptime InvalidAcknowledgement = 9
    comptime Case = Variant[
        _Identity,
        _Codec,
        _Backend[Self.B],
        _Unavailable[Self.B],
        _Uncertain[Self.B],
        _VersionMismatch,
        _Corrupt,
        _BatchMismatch,
        _InvalidAcknowledgement,
    ]
    var _case: Self.Case

    def __init__(out self, *, var value: Self.Case):
        self._case = value^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.B]()
        require_owned_capture[SchemaIssue]()
        require_owned_capture[SharedPreparedBytes]()

    @staticmethod
    def identity(var error: KeyError) -> Self:
        return Self(value=Self.Case(_Identity(error^)))

    @staticmethod
    def codec(var error: SchemaIssue) -> Self:
        return Self(value=Self.Case(_Codec(error^)))

    @staticmethod
    def backend(var error: Self.B) -> Self:
        return Self(value=Self.Case(_Backend[Self.B](error^)))

    @staticmethod
    def unavailable(var error: Self.B) -> Self:
        return Self(value=Self.Case(_Unavailable[Self.B](error^)))

    @staticmethod
    def uncertain(
        operation: PersistenceMutation,
        var key: Outcome[SharedPreparedBytes, MemoryError],
        var source: Self.B,
    ) -> Self:
        return Self(
            value=Self.Case(_Uncertain[Self.B](operation, key^, source^))
        )

    @staticmethod
    def version_mismatch() -> Self:
        return Self(value=Self.Case(_VersionMismatch()))

    @staticmethod
    def corrupt(var error: SchemaIssue) -> Self:
        return Self(value=Self.Case(_Corrupt(error^)))

    @staticmethod
    def batch_mismatch() -> Self:
        return Self(value=Self.Case(_BatchMismatch()))

    @staticmethod
    def invalid_acknowledgement(
        operation: PersistenceMutation,
        var key: Outcome[SharedPreparedBytes, MemoryError],
    ) -> Self:
        return Self(value=Self.Case(_InvalidAcknowledgement(operation, key^)))

    def kind(self) -> Int:
        if self._case.isa[_Identity]():
            return Self.Identity
        if self._case.isa[_Codec]():
            return Self.Codec
        if self._case.isa[_Backend[Self.B]]():
            return Self.Backend
        if self._case.isa[_Unavailable[Self.B]]():
            return Self.Unavailable
        if self._case.isa[_Uncertain[Self.B]]():
            return Self.Uncertain
        if self._case.isa[_VersionMismatch]():
            return Self.VersionMismatch
        if self._case.isa[_Corrupt]():
            return Self.Corrupt
        if self._case.isa[_BatchMismatch]():
            return Self.BatchMismatch
        return Self.InvalidAcknowledgement

    def take_backend(deinit self) raises Self -> Self.B:
        if not self._case.isa[_Backend[Self.B]]():
            raise self^
        return self._case^.unwrap[_Backend[Self.B]]().take()

    def take_identity(deinit self) raises Self -> KeyError:
        if not self._case.isa[_Identity]():
            raise self^
        return self._case^.unwrap[_Identity]().take()

    def take_codec(deinit self) raises Self -> SchemaIssue:
        if not self._case.isa[_Codec]():
            raise self^
        return self._case^.unwrap[_Codec]().take()

    def take_unavailable(deinit self) raises Self -> Self.B:
        if not self._case.isa[_Unavailable[Self.B]]():
            raise self^
        return self._case^.unwrap[_Unavailable[Self.B]]().take()

    def take_corrupt(deinit self) raises Self -> SchemaIssue:
        if not self._case.isa[_Corrupt]():
            raise self^
        return self._case^.unwrap[_Corrupt]().take()

    def take_uncertain(
        deinit self,
    ) raises Self -> Tuple[
        PersistenceMutation, Outcome[SharedPreparedBytes, MemoryError], Self.B
    ]:
        if not self._case.isa[_Uncertain[Self.B]]():
            raise self^
        return self._case^.unwrap[_Uncertain[Self.B]]().into_parts()

    def take_invalid_acknowledgement(
        deinit self,
    ) raises Self -> Tuple[
        PersistenceMutation, Outcome[SharedPreparedBytes, MemoryError]
    ]:
        if not self._case.isa[_InvalidAcknowledgement]():
            raise self^
        return self._case^.unwrap[_InvalidAcknowledgement]().into_parts()
