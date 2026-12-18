"""Typed optional owned direction witnesses; captures retain selected controls."""
from ..context import ParseContext
from std.builtin.rebind import rebind
from ..issue import SchemaIssue
from ..owned_writer import JsonWriter
from ...core.computation import Effect, HasMemory
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...memory.storage import PreparedMemory, SharedErasedLease, MemoryError


@fieldwise_init
struct OwnedValidation[A: Movable & Deinitable, R: HasMemory](
    Movable, UnsafeAuditedCapture
):
    var owner: SharedErasedLease
    var invoke: def(
        Pointer[UInt8, MutUnsafeUntrackedOrigin],
        var Self.A,
        var Optional[ParseContext],
    ) thin -> Effect[Self.A, SchemaIssue, Self.R]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.R]()

    @staticmethod
    def new[
        F: def(var Self.A, var Optional[ParseContext]) -> Effect[
            Self.A, SchemaIssue, Self.R
        ]
    ](var callback: F, memory: PreparedMemory) raises MemoryError -> Self:
        require_owned_capture[F]()
        return Self(
            memory.reserve[F]().initialize(callback^).erase().share(),
            Self._invoke[F],
        )

    @staticmethod
    def _invoke[
        F: def(var Self.A, var Optional[ParseContext]) -> Effect[
            Self.A, SchemaIssue, Self.R
        ]
    ](
        pointer: Pointer[UInt8, MutUnsafeUntrackedOrigin],
        var value: Self.A,
        var context: Optional[ParseContext],
    ) -> Effect[Self.A, SchemaIssue, Self.R]:
        return pointer.unsafe_bitcast[F]()[](value^, context^)

    @staticmethod
    def simple[
        F: def(var Self.A) -> Effect[Self.A, SchemaIssue, Self.R]
    ](var callback: F, memory: PreparedMemory) raises MemoryError -> Self:
        require_owned_capture[F]()
        return Self(
            memory.reserve[F]().initialize(callback^).erase().share(),
            Self._simple[F],
        )

    @staticmethod
    def _simple[
        F: def(var Self.A) -> Effect[Self.A, SchemaIssue, Self.R]
    ](
        pointer: Pointer[UInt8, MutUnsafeUntrackedOrigin],
        var value: Self.A,
        var context: Optional[ParseContext],
    ) -> Effect[Self.A, SchemaIssue, Self.R]:
        return pointer.unsafe_bitcast[F]()[](value^)

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.owner.try_clone(), self.invoke)

    def call(
        self, var value: Self.A, var context: Optional[ParseContext]
    ) -> Effect[Self.A, SchemaIssue, Self.R]:
        return self.invoke(self.owner._unsafe_data(), value^, context^)


@fieldwise_init
struct OwnedWriter[A: Movable & Deinitable, R: HasMemory](
    Movable, UnsafeAuditedCapture
):
    var owner: SharedErasedLease
    var invoke: def(
        Pointer[UInt8, MutUnsafeUntrackedOrigin], var Self.A, var JsonWriter
    ) thin -> Effect[JsonWriter, SchemaIssue, Self.R]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.R]()

    @staticmethod
    def new[
        F: def(var Self.A, var JsonWriter) -> Effect[
            JsonWriter, SchemaIssue, Self.R
        ]
    ](var callback: F, memory: PreparedMemory) raises MemoryError -> Self:
        require_owned_capture[F]()
        return Self(
            memory.reserve[F]().initialize(callback^).erase().share(),
            Self._invoke[F],
        )

    @staticmethod
    def _invoke[
        F: def(var Self.A, var JsonWriter) -> Effect[
            JsonWriter, SchemaIssue, Self.R
        ]
    ](
        pointer: Pointer[UInt8, MutUnsafeUntrackedOrigin],
        var value: Self.A,
        var writer: JsonWriter,
    ) -> Effect[JsonWriter, SchemaIssue, Self.R]:
        return pointer.unsafe_bitcast[F]()[](value^, writer^)

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.owner.try_clone(), self.invoke)

    def call(
        self, var value: Self.A, var writer: JsonWriter
    ) -> Effect[JsonWriter, SchemaIssue, Self.R]:
        return self.invoke(self.owner._unsafe_data(), value^, writer^)


@fieldwise_init
struct BorrowedDefault[A: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    var owner: SharedErasedLease
    var invoke: def(
        Pointer[UInt8, MutUnsafeUntrackedOrigin], Self.A, mut Optional[ParseContext]
    ) thin raises SchemaIssue -> None

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()

    @staticmethod
    def from_codec[
        C: ContextualCodec
    ](var codec: C, memory: PreparedMemory) raises MemoryError -> Self where (
        C.A == Self.A
    ):
        require_owned_capture[C]()
        return Self(
            memory.reserve[C]().initialize(codec^).erase().share(),
            Self._invoke[C],
        )

    @staticmethod
    def _invoke[
        C: ContextualCodec
    ](
        pointer: Pointer[UInt8, MutUnsafeUntrackedOrigin],
        value: Self.A,
        mut context: Optional[ParseContext],
    ) raises SchemaIssue where (C.A == Self.A):
        pointer.unsafe_bitcast[C]()[].validate_default_in_ref(
            rebind[C.A](value), context
        )

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.owner.try_clone(), self.invoke)

    def call(
        self, value: Self.A, mut context: Optional[ParseContext]
    ) raises SchemaIssue:
        self.invoke(self.owner._unsafe_data(), value, context)


from ..effect import ContextualCodec
