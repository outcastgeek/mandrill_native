"""Leased journal pages and source-history validation."""
from .types import JournalCursor, JournalStream, JournalEntry, JournalError
from ..memory.buffer import PreparedValues
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from std.utils import Variant


@fieldwise_init
struct JournalRead(Movable):
    var entries: PreparedValues[JournalEntry]
    var next: JournalCursor
    var has_more: Bool

    def into_parts(
        deinit self,
    ) -> Tuple[PreparedValues[JournalEntry], JournalCursor, Bool]:
        return self.entries^, self.next, self.has_more


@fieldwise_init
struct _CompleteRead(Movable):
    var value: JournalRead

    def take(deinit self) -> JournalRead:
        return self.value^


@fieldwise_init
struct _ReadBoundary[tag: Int](ImplicitlyCopyable):
    var value: JournalCursor


struct JournalReadOutcome(Movable, UnsafeAuditedCapture):
    comptime Complete = 1
    comptime HistoryTruncated = 2
    comptime CursorAhead = 3
    var kind: Int
    var read: Optional[JournalRead]
    var boundary: JournalCursor
    comptime Case = Variant[_CompleteRead, _ReadBoundary[2], _ReadBoundary[3]]

    def __init__(out self, var value: Self.Case):
        self.read = None
        self.boundary = JournalCursor(0)
        if value.isa[_CompleteRead]():
            self.kind = Self.Complete
            self.read = value^.unwrap[_CompleteRead]().take()
        elif value.isa[_ReadBoundary[2]]():
            self.kind = Self.HistoryTruncated
            self.boundary = value^.unwrap[_ReadBoundary[2]]().value
        else:
            self.kind = Self.CursorAhead
            self.boundary = value^.unwrap[_ReadBoundary[3]]().value

    @staticmethod
    def complete(var read: JournalRead) -> Self:
        return Self(_CompleteRead(read^))

    @staticmethod
    def history_truncated(first_available: JournalCursor) -> Self:
        return Self(_ReadBoundary[2](first_available))

    @staticmethod
    def cursor_ahead(current: JournalCursor) -> Self:
        return Self(_ReadBoundary[3](current))

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[JournalEntry]()


struct JournalReadViolation(ImplicitlyCopyable, Movable, Writable):
    comptime PageLimitExceeded = 1
    comptime WrongStream = 2
    comptime SequenceExhausted = 3
    comptime NonContiguous = 4
    comptime CursorMismatch = 5
    comptime EmptyPageWithMore = 6
    var code: Int
    var expected: UInt64
    var actual: UInt64

    def __init__(out self, code: Int, expected: UInt64 = 0, actual: UInt64 = 0):
        self.code = code
        self.expected = expected
        self.actual = actual


def validate_journal_positions[
    C: Movable & Deinitable, at: def(C, Int) thin -> Tuple[UInt64, Bool]
](
    context: C,
    count: Int,
    next: JournalCursor,
    has_more: Bool,
    after: JournalCursor,
    limit: Int,
) raises JournalReadViolation:
    if count > limit:
        raise JournalReadViolation(
            JournalReadViolation.PageLimitExceeded,
            UInt64(max(limit, 0)),
            UInt64(count),
        )
    if count == 0 and has_more:
        raise JournalReadViolation(JournalReadViolation.EmptyPageWithMore)
    var cursor = after.value()
    for index in range(count):
        var sequence, matches = at(context, index)
        if not matches:
            raise JournalReadViolation(
                JournalReadViolation.WrongStream, actual=sequence
            )
        if cursor == UInt64.max:
            raise JournalReadViolation(JournalReadViolation.SequenceExhausted)
        cursor += 1
        if sequence != cursor:
            raise JournalReadViolation(
                JournalReadViolation.NonContiguous, cursor, sequence
            )
    if next.value() != cursor:
        raise JournalReadViolation(
            JournalReadViolation.CursorMismatch, cursor, next.value()
        )


@fieldwise_init
struct _ReadPositions[po: ImmOrigin, so: ImmOrigin](Movable):
    var page: Pointer[JournalRead, Self.po]
    var stream: Pointer[JournalStream, Self.so]

    @staticmethod
    def at(context: Self, index: Int) -> Tuple[UInt64, Bool]:
        ref entry = context.page[].entries._unsafe_at(index)
        return (
            entry.sequence,
            entry.event.journal == context.stream[].journal
            and entry.event.aggregate == context.stream[].aggregate,
        )


def validate_journal_read(
    page: JournalRead, stream: JournalStream, after: JournalCursor, limit: Int
) raises JournalReadViolation:
    var positions = _ReadPositions(Pointer(to=page), Pointer(to=stream))
    validate_journal_positions[type_of(positions), type_of(positions).at](
        positions, len(page.entries), page.next, page.has_more, after, limit
    )


@fieldwise_init
struct CompactionOutcome(ImplicitlyCopyable, Movable):
    var changed: Bool
    var removed: Int
    var first_available: JournalCursor
