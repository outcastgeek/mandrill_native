"""Closed, owned storage shapes for terminal outcomes and their diagnostics."""
from std.utils import Variant
from std.collections.string import StringSpan
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...core.defect import Defect, DefectKind
from ...encoding.owned import EncodingBytes
from ...memory.storage import PreparedMemory, SharedSlot, MemoryError
from ...memory.buffer import PreparedValues


struct StoredDefect(Movable, UnsafeAuditedCapture):
    var _kind: DefectKind
    var _message: SharedSlot[EncodingBytes]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[SharedSlot[EncodingBytes]]()

    def __init__(
        out self, *, kind: DefectKind, var message: SharedSlot[EncodingBytes]
    ):
        self._kind = kind
        self._message = message^

    @staticmethod
    def from_defect(
        defect: Defect, memory: PreparedMemory
    ) raises MemoryError -> Self:
        return Self.from_parts(defect.kind(), defect.message(), memory)

    @staticmethod
    def from_parts(
        kind: DefectKind, message: StringSpan, memory: PreparedMemory
    ) raises MemoryError -> Self:
        var text = EncodingBytes(memory)
        text.extend(message.as_bytes())
        return Self(
            kind=kind,
            message=memory.reserve[EncodingBytes]().initialize(text^).share(),
        )

    def kind(self) -> DefectKind:
        return self._kind

    def message(self) -> StringSpan[origin_of(self)]:
        var data = self._message.value().as_slice()
        return StringSpan(
            unsafe_from_utf8=Span(
                unsafe_ptr=Pointer[UInt8, origin_of(self)](
                    unsafe_from_address=Int(data.unsafe_ptr())
                ),
                length=len(data),
            )
        )

    def try_clone(self) raises MemoryError -> Self:
        return Self(kind=self._kind, message=self._message.try_clone())


@fieldwise_init
struct _Succeeded(ImplicitlyCopyable, Movable):
    pass


@fieldwise_init
struct _Interrupted(ImplicitlyCopyable, Movable):
    pass


@fieldwise_init
struct _Expected[E: Movable & Deinitable](Movable):
    var value: Self.E

    def take(deinit self) -> Self.E:
        return self.value^


@fieldwise_init
struct _Success[A: Movable & Deinitable](Movable):
    var value: Self.A

    def take(deinit self) -> Self.A:
        return self.value^


struct StoredPrimary[E: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    var _arm: Variant[_Succeeded, _Expected[Self.E], StoredDefect, _Interrupted]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()

    def __init__(
        out self,
        *,
        var arm: Variant[
            _Succeeded, _Expected[Self.E], StoredDefect, _Interrupted
        ],
    ):
        self._arm = arm^

    @staticmethod
    def succeeded() -> Self:
        return Self(
            arm=Variant[
                _Succeeded, _Expected[Self.E], StoredDefect, _Interrupted
            ](_Succeeded())
        )

    @staticmethod
    def failed(var error: Self.E) -> Self:
        return Self(
            arm=Variant[
                _Succeeded, _Expected[Self.E], StoredDefect, _Interrupted
            ](_Expected[Self.E](error^))
        )

    @staticmethod
    def defected(var defect: StoredDefect) -> Self:
        return Self(
            arm=Variant[
                _Succeeded, _Expected[Self.E], StoredDefect, _Interrupted
            ](defect^)
        )

    @staticmethod
    def interrupted() -> Self:
        return Self(
            arm=Variant[
                _Succeeded, _Expected[Self.E], StoredDefect, _Interrupted
            ](_Interrupted())
        )

    def into_parts(
        deinit self,
    ) -> Variant[_Succeeded, _Expected[Self.E], StoredDefect, _Interrupted]:
        return self._arm^


struct StoredCleanup[E: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    var _arm: Variant[_Expected[Self.E], StoredDefect, _Interrupted]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()

    def __init__(
        out self,
        *,
        var arm: Variant[_Expected[Self.E], StoredDefect, _Interrupted],
    ):
        self._arm = arm^

    @staticmethod
    def failed(var error: Self.E) -> Self:
        return Self(
            arm=Variant[_Expected[Self.E], StoredDefect, _Interrupted](
                _Expected[Self.E](error^)
            )
        )

    @staticmethod
    def defected(var defect: StoredDefect) -> Self:
        return Self(
            arm=Variant[_Expected[Self.E], StoredDefect, _Interrupted](defect^)
        )

    @staticmethod
    def interrupted() -> Self:
        return Self(
            arm=Variant[_Expected[Self.E], StoredDefect, _Interrupted](
                _Interrupted()
            )
        )

    def into_parts(
        deinit self,
    ) -> Variant[_Expected[Self.E], StoredDefect, _Interrupted]:
        return self._arm^


@fieldwise_init
struct StoredFinalization[E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    """The separate first child makes an empty cleanup report unrepresentable.
    """

    var primary: StoredPrimary[Self.E]
    var first: StoredCleanup[Self.E]
    var rest: PreparedValues[StoredCleanup[Self.E]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.E]()


struct StoredOutcome[A: Movable & Deinitable, E: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var _arm: Variant[
        _Success[Self.A],
        _Expected[Self.E],
        StoredDefect,
        _Interrupted,
        StoredFinalization[Self.E],
    ]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()

    def __init__(
        out self,
        *,
        var arm: Variant[
            _Success[Self.A],
            _Expected[Self.E],
            StoredDefect,
            _Interrupted,
            StoredFinalization[Self.E],
        ],
    ):
        self._arm = arm^

    @staticmethod
    def success(var value: Self.A) -> Self:
        return Self(
            arm=Variant[
                _Success[Self.A],
                _Expected[Self.E],
                StoredDefect,
                _Interrupted,
                StoredFinalization[Self.E],
            ](_Success[Self.A](value^))
        )

    @staticmethod
    def failure(var value: Self.E) -> Self:
        return Self(
            arm=Variant[
                _Success[Self.A],
                _Expected[Self.E],
                StoredDefect,
                _Interrupted,
                StoredFinalization[Self.E],
            ](_Expected[Self.E](value^))
        )

    @staticmethod
    def defect(var value: StoredDefect) -> Self:
        return Self(
            arm=Variant[
                _Success[Self.A],
                _Expected[Self.E],
                StoredDefect,
                _Interrupted,
                StoredFinalization[Self.E],
            ](value^)
        )

    @staticmethod
    def interrupted() -> Self:
        return Self(
            arm=Variant[
                _Success[Self.A],
                _Expected[Self.E],
                StoredDefect,
                _Interrupted,
                StoredFinalization[Self.E],
            ](_Interrupted())
        )

    @staticmethod
    def finalization_failed(var value: StoredFinalization[Self.E]) -> Self:
        return Self(
            arm=Variant[
                _Success[Self.A],
                _Expected[Self.E],
                StoredDefect,
                _Interrupted,
                StoredFinalization[Self.E],
            ](value^)
        )

    def into_parts(
        deinit self,
    ) -> Variant[
        _Success[Self.A],
        _Expected[Self.E],
        StoredDefect,
        _Interrupted,
        StoredFinalization[Self.E],
    ]:
        return self._arm^


from ...core.outcome import (
    Outcome,
    FailureReason,
    PrimaryOutcome,
    CleanupFailure,
    Finalization,
    Succeeded,
    Interrupted,
    Refusal,
    ProviderFailure,
    _Failure as SourceFailure,
)
from ...core.defect import LibraryDefect


def _refusal_diagnostic(
    value: Refusal, memory: PreparedMemory
) raises MemoryError -> StoredDefect:
    """Runtime admission facts become diagnostics, never serialized live custody.
    """
    var text = EncodingBytes(memory)
    text.write(
        t"Refusal(code={value.code}, requested_bytes={value.requested_bytes},"
    )
    text.write(t" available_bytes={value.available_bytes},")
    text.write(t" alignment={value.alignment},")
    text.write(t" retained_source={value.has_source_cause()})")
    text.check_write()
    return StoredDefect(
        kind=DefectKind.Library(LibraryDefect.RuntimeStorageRefused),
        message=memory.reserve[EncodingBytes]().initialize(text^).share(),
    )


def _provider_diagnostic(
    value: ProviderFailure, memory: PreparedMemory
) raises MemoryError -> StoredDefect:
    # Provider integer codes have no cross-provider LibraryDefect identity.
    var text = EncodingBytes(memory)
    t"ProviderFailure(provider={value.provider}, code={value.code})".write_to(
        text
    )
    text.check_write()
    return StoredDefect(
        kind=DefectKind.Custom,
        message=memory.reserve[EncodingBytes]().initialize(text^).share(),
    )


def _stored_primary[
    E: Movable & Deinitable
](
    var primary: PrimaryOutcome[E], memory: PreparedMemory
) raises MemoryError -> StoredPrimary[E]:
    var arm = primary^._take_arm()
    if arm.isa[Succeeded]():
        return StoredPrimary[E].succeeded()
    if arm.isa[Interrupted]():
        return StoredPrimary[E].interrupted()
    if arm.isa[SourceFailure[E]]():
        var failure = arm^.unwrap[SourceFailure[E]]()
        return StoredPrimary[E].failed(failure^.take())
    if arm.isa[Defect]():
        return StoredPrimary[E].defected(
            StoredDefect.from_defect(arm[Defect], memory)
        )
    if arm.isa[Refusal]():
        return StoredPrimary[E].defected(
            _refusal_diagnostic(arm[Refusal], memory)
        )
    return StoredPrimary[E].defected(
        _provider_diagnostic(arm[ProviderFailure], memory)
    )


def _stored_cleanup[
    E: Movable & Deinitable
](
    var failure: CleanupFailure[E], memory: PreparedMemory
) raises MemoryError -> StoredCleanup[E]:
    var arm = failure^._take_arm()
    if arm.isa[Interrupted]():
        return StoredCleanup[E].interrupted()
    if arm.isa[SourceFailure[E]]():
        var error = arm^.unwrap[SourceFailure[E]]()
        return StoredCleanup[E].failed(error^.take())
    if arm.isa[Defect]():
        return StoredCleanup[E].defected(
            StoredDefect.from_defect(arm[Defect], memory)
        )
    if arm.isa[Refusal]():
        return StoredCleanup[E].defected(
            _refusal_diagnostic(arm[Refusal], memory)
        )
    return StoredCleanup[E].defected(
        _provider_diagnostic(arm[ProviderFailure], memory)
    )


def _store_exit[
    A: Movable & Deinitable, E: Movable & Deinitable
](
    var outcome: Outcome[A, FailureReason[E]], memory: PreparedMemory
) raises MemoryError -> StoredOutcome[A, E]:
    try:
        var value = outcome^.take()
        return StoredOutcome[A, E].success(value^)
    except reason:
        var arm = reason^._take_arm()
        if arm.isa[SourceFailure[E]]():
            var error = arm^.unwrap[SourceFailure[E]]()
            return StoredOutcome[A, E].failure(error^.take())
        if arm.isa[Interrupted]():
            return StoredOutcome[A, E].interrupted()
        if arm.isa[Defect]():
            return StoredOutcome[A, E].defect(
                StoredDefect.from_defect(arm[Defect], memory)
            )
        if arm.isa[Refusal]():
            return StoredOutcome[A, E].defect(
                _refusal_diagnostic(arm[Refusal], memory)
            )
        if arm.isa[ProviderFailure]():
            return StoredOutcome[A, E].defect(
                _provider_diagnostic(arm[ProviderFailure], memory)
            )
        var report = arm^.unwrap[Finalization[E]]()
        var primary, cleanups = report^._take_parts()
        var rest = PreparedValues[StoredCleanup[E]](
            memory, max(0, cleanups.count() - 1)
        )
        var first = cleanups.pop()
        # A live Finalization always has its separately admitted first child.
        if not first:
            raise MemoryError(MemoryError.UnsupportedRunContract)
        var stored_first = _stored_cleanup(first.take(), memory)
        while case .some(var child) = cleanups.pop():
            rest.append(_stored_cleanup(child^, memory))
        return StoredOutcome[A, E].finalization_failed(
            StoredFinalization[E](
                _stored_primary(primary^, memory), stored_first^, rest^
            )
        )


__extension StoredOutcome:
    @staticmethod
    def from_exit(
        var outcome: Outcome[Self.A, FailureReason[Self.E]],
        memory: PreparedMemory,
    ) raises MemoryError -> Self:
        """Consume a complete exit into selected diagnostic and cleanup storage.

        A physical refusal retires conversion-owned values exactly once and
        propagates the actual MemoryError.
        """
        return _store_exit(outcome^, memory)
