"""Typed infrastructure identity and explicitly owned diagnostic custody."""
from std.collections.string.error import UTF8Error
from ..memory.storage import (
    PreparedMemory,
    MemoryError,
    SharedSlot,
    BufferLease,
    Reservation,
    SlotPool,
    PoolLease,
    MemoryPlan,
    Partition,
    _checked_add,
    _checked_mul,
)
from ..memory.buffer import PreparedValues
from std.sys import size_of
from std.utils.lock import BlockingSpinLock, BlockingScopedLock
from std.collections import Array
from std.utils import Variant
from ..encoding.bytes import SharedPreparedBytes
from ..encoding.owned import EncodingBytes
from ..encoding.text import RegionalText
from .capture import UnsafeAuditedCapture


struct LibraryDefect(Equatable, ImplicitlyCopyable, Movable, Writable):
    var _unsafe_code: Int
    var omitted: UInt
    var saturated: Bool

    def __init__(
        out self,
        *,
        unsafe_code: Int,
        omitted: UInt = 0,
        saturated: Bool = False,
    ):
        self._unsafe_code = unsafe_code
        self.omitted = omitted
        self.saturated = saturated

    comptime MissingEffectRecipe = Self(unsafe_code=0)
    comptime PreparedEnvironmentUnpublished = Self(unsafe_code=1)
    comptime PreparedEnvironmentAliasMismatch = Self(unsafe_code=2)
    comptime PreparedProviderHandoffRefused = Self(unsafe_code=3)
    comptime PreparedConstructionUnbound = Self(unsafe_code=4)
    comptime MissingInterpreterOutcome = Self(unsafe_code=5)
    comptime WorkflowConsumed = Self(unsafe_code=6)
    comptime BindingConsumed = Self(unsafe_code=7)
    comptime ResourceScopeEnded = Self(unsafe_code=8)
    comptime ResourceReleasedTwice = Self(unsafe_code=9)
    comptime ResourceBodyConsumed = Self(unsafe_code=10)
    comptime ScopeFinalizerConsumed = Self(unsafe_code=11)
    comptime ScopeRegistrationClosed = Self(unsafe_code=12)
    comptime ScopeOutcomeConsumed = Self(unsafe_code=13)
    comptime ScopeOwnerDropped = Self(unsafe_code=14)
    comptime ScopeCloseDriverDropped = Self(unsafe_code=15)
    comptime RunDriverDropped = Self(unsafe_code=16)
    comptime RunOutcomeConsumed = Self(unsafe_code=17)
    comptime ScheduledTaskDropped = Self(unsafe_code=18)
    comptime TaskSubmissionRejected = Self(unsafe_code=19)
    comptime FiberOutcomeConsumed = Self(unsafe_code=20)
    comptime FiberOutcomeShared = Self(unsafe_code=21)
    comptime FiberObservationOwnership = Self(unsafe_code=22)
    comptime ParallelResultMissing = Self(unsafe_code=23)
    comptime DeferredOutcomeConsumed = Self(unsafe_code=24)
    comptime DeferredOutcomeShared = Self(unsafe_code=25)
    comptime QueueOfferConsumed = Self(unsafe_code=26)
    comptime ScheduledJobDropped = Self(unsafe_code=27)
    comptime JobCallbackConsumed = Self(unsafe_code=28)
    comptime JobSubmissionRejected = Self(unsafe_code=29)
    comptime CleanupOverflow = Self(unsafe_code=30)
    comptime ClockDeadlineOverflow = Self(unsafe_code=31)
    comptime ScheduleCountOverflow = Self(unsafe_code=32)
    comptime InvalidSchedulePolicy = Self(unsafe_code=33)
    comptime StreamCollectionLimitExceeded = Self(unsafe_code=34)
    comptime StreamProducerSlotMissing = Self(unsafe_code=35)
    comptime StreamBufferValueMissing = Self(unsafe_code=36)
    comptime RequestResolverUnexpectedSuccess = Self(unsafe_code=37)
    comptime MissingScheduleRecipe = Self(unsafe_code=38)
    comptime ProviderClosed = Self(unsafe_code=39)
    comptime ProviderCapacityFull = Self(unsafe_code=40)
    comptime RuntimeStorageRefused = Self(unsafe_code=41)
    comptime ProviderCountOverflow = Self(unsafe_code=42)
    comptime ProviderWorkersInsufficient = Self(unsafe_code=43)
    comptime NativeCompletionPanicked = Self(unsafe_code=44)
    comptime PoolClosed = Self(unsafe_code=45)
    comptime PoolCountOverflow = Self(unsafe_code=46)
    comptime PoolLeaseEnded = Self(unsafe_code=47)
    comptime PoolResourceDropped = Self(unsafe_code=48)
    comptime PoolReleaseDriverDropped = Self(unsafe_code=49)
    comptime PoolShutdownDriverDropped = Self(unsafe_code=50)
    comptime CacheClosed = Self(unsafe_code=51)
    comptime CacheShutdownDriverDropped = Self(unsafe_code=52)
    comptime WeakCacheLoadConsumed = Self(unsafe_code=53)
    comptime WeakCacheKeyDropped = Self(unsafe_code=54)
    comptime StreamReaderStillOwned = Self(unsafe_code=55)
    comptime InvalidRandomSample = Self(unsafe_code=56)
    comptime SyncCallbackConsumed = Self(unsafe_code=57)
    comptime TraceCountOverflow = Self(unsafe_code=58)
    comptime FutureFactoryConsumed = Self(unsafe_code=59)
    comptime ExternalIoFailure = Self(unsafe_code=60)
    comptime InvalidUtf8 = Self(unsafe_code=61)
    comptime OrdinaryLoggingRoleUnavailable = Self(unsafe_code=62)
    comptime PreparedLoggingRoleUnavailable = Self(unsafe_code=63)
    comptime TracingRedactorUnavailable = Self(unsafe_code=64)
    comptime TelemetryContextOwnerLost = Self(unsafe_code=65)
    comptime InvalidConsoleChannel = Self(unsafe_code=66)
    comptime HttpReadInterrupted = Self(unsafe_code=67)
    comptime HttpReadsClosed = Self(unsafe_code=68)
    comptime HttpConstructionCancelled = Self(unsafe_code=69)
    comptime NativeChildFailed = Self(unsafe_code=70)
    comptime ChildResultMissing = Self(unsafe_code=71)
    comptime CleanupAllocationRootChanged = Self(unsafe_code=72)
    comptime ScopeChildCompletionUnavailable = Self(unsafe_code=73)

    def code(self) -> Int:
        return self._unsafe_code

    @staticmethod
    def cleanup_overflow(omitted: UInt, saturated: Bool) -> Self:
        return Self(
            unsafe_code=Self.CleanupOverflow._unsafe_code,
            omitted=omitted,
            saturated=saturated,
        )

    def __eq__(self, other: Self) -> Bool:
        return (
            self._unsafe_code == other._unsafe_code
            and self.omitted == other.omitted
            and self.saturated == other.saturated
        )

    def __ne__(self, other: Self) -> Bool:
        return not self == other

    def message(self) -> StaticString:
        match self._unsafe_code:
            case 0:
                return "Missing Effect recipe"
            case 1:
                return "Prepared environment has not been published"
            case 2:
                return "Prepared environment alias type mismatch"
            case 3:
                return "Prepared provider handoff invariant violated"
            case 4:
                return "Prepared construction invariant violated"
            case 5:
                return "Interpreter completed without an outcome"
            case 6:
                return "Workflow was consumed"
            case 7:
                return "Binding was consumed"
            case 8:
                return "Resource scope has ended"
            case 9:
                return "Resource released twice"
            case 10:
                return "Resource body was consumed"
            case 11:
                return "Scope finalizer consumed"
            case 12:
                return "Cannot register in a closing or closed scope"
            case 13:
                return "Scope cleanup outcome already consumed"
            case 14:
                return "Scope owner dropped before closing"
            case 15:
                return "Scope close driver dropped before settlement"
            case 16:
                return "Owned run driver dropped before settlement"
            case 17:
                return "Owned run outcome already consumed"
            case 18:
                return "Scheduled task dropped before settlement"
            case 19:
                return "Task submission rejected by its provider"
            case 20:
                return "Fiber outcome already consumed by an observer or scope"
            case 21:
                return "Fiber outcome still has shared owners"
            case 22:
                return "Fiber observation ownership transition was invalid"
            case 23:
                return "Parallel result slot was missing or already filled"
            case 24:
                return "Deferred outcome already consumed by an observer"
            case 25:
                return "Deferred outcome still has shared owners"
            case 26:
                return "Owned queue offer candidate already consumed"
            case 27:
                return "Scheduled worker job dropped before settlement"
            case 28:
                return "Owned worker callback already consumed"
            case 29:
                return "Worker job submission rejected by its provider"
            case 30:
                return "Cleanup failures exceeded reserved capacity"
            case 31:
                return "Clock deadline exceeds its representable time range"
            case 32:
                return "Schedule recurrence count overflowed"
            case 33:
                return "Schedule policy is invalid"
            case 34:
                return "Stream exceeded the caller's collection limit"
            case 35:
                return "Stream producer slot was missing during observation"
            case 36:
                return "Stream buffer value was missing during admission"
            case 37:
                return "Failure-only request conversion received success"
            case 38:
                return "Schedule recipe was missing"
            case 39:
                return "Provider admission is closed"
            case 40:
                return "Provider admission capacity is full"
            case 41:
                return "The selected run storage refused interpreter admission"
            case 42:
                return "Provider operation count overflowed"
            case 43:
                return "Provider has insufficient independent workers"
            case 44:
                return "Native completion callback panicked"
            case 45:
                return "Pool is closed"
            case 46:
                return "Pool resource count overflowed"
            case 47:
                return "Pool lease has ended"
            case 48:
                return "Pool resource dropped without awaited disposal"
            case 49:
                return "Pool release driver dropped before settlement"
            case 50:
                return "Pool shutdown driver dropped before settlement"
            case 51:
                return "Cache is closed"
            case 52:
                return "Cache shutdown driver dropped before settlement"
            case 53:
                return "Weak cache miss loader already consumed"
            case 54:
                return "Weak cache key no longer has an owner"
            case 55:
                return "Async stream reader is still owned during release"
            case 56:
                return "Random sample is outside the unit interval"
            case 57:
                return "Owned synchronous callback already consumed"
            case 58:
                return "Tracer span count overflowed"
            case 59:
                return "Owned future factory already consumed"
            case 60:
                return "An external I/O operation failed"
            case 61:
                return "Input is not valid UTF-8"
            case 62:
                return "Ordinary logging role unavailable"
            case 63:
                return "Prepared logging role unavailable"
            case 64:
                return "Tracing redactor unavailable"
            case 65:
                return "Telemetry context owner lost"
            case 66:
                return "Invalid console channel"
            case 67:
                return "HTTP read interrupted"
            case 68:
                return "HTTP reads closed"
            case 69:
                return "HTTP construction cancelled"
            case 70:
                return "Native Effect child failed"
            case 71:
                return "Effect child result missing"
            case 72:
                return "Cleanup allocation root changed"
            case 73:
                return "Scope child completion unavailable"
            case _:
                return "Unknown library defect"

    def name(self) -> StaticString:
        match self._unsafe_code:
            case 0:
                return "MissingEffectRecipe"
            case 1:
                return "PreparedEnvironmentUnpublished"
            case 2:
                return "PreparedEnvironmentAliasMismatch"
            case 3:
                return "PreparedProviderHandoffRefused"
            case 4:
                return "PreparedConstructionUnbound"
            case 5:
                return "MissingInterpreterOutcome"
            case 6:
                return "WorkflowConsumed"
            case 7:
                return "BindingConsumed"
            case 8:
                return "ResourceScopeEnded"
            case 9:
                return "ResourceReleasedTwice"
            case 10:
                return "ResourceBodyConsumed"
            case 11:
                return "ScopeFinalizerConsumed"
            case 12:
                return "ScopeRegistrationClosed"
            case 13:
                return "ScopeOutcomeConsumed"
            case 14:
                return "ScopeOwnerDropped"
            case 15:
                return "ScopeCloseDriverDropped"
            case 16:
                return "RunDriverDropped"
            case 17:
                return "RunOutcomeConsumed"
            case 18:
                return "ScheduledTaskDropped"
            case 19:
                return "TaskSubmissionRejected"
            case 20:
                return "FiberOutcomeConsumed"
            case 21:
                return "FiberOutcomeShared"
            case 22:
                return "FiberObservationOwnership"
            case 23:
                return "ParallelResultMissing"
            case 24:
                return "DeferredOutcomeConsumed"
            case 25:
                return "DeferredOutcomeShared"
            case 26:
                return "QueueOfferConsumed"
            case 27:
                return "ScheduledJobDropped"
            case 28:
                return "JobCallbackConsumed"
            case 29:
                return "JobSubmissionRejected"
            case 30:
                return "CleanupOverflow"
            case 31:
                return "ClockDeadlineOverflow"
            case 32:
                return "ScheduleCountOverflow"
            case 33:
                return "InvalidSchedulePolicy"
            case 34:
                return "StreamCollectionLimitExceeded"
            case 35:
                return "StreamProducerSlotMissing"
            case 36:
                return "StreamBufferValueMissing"
            case 37:
                return "RequestResolverUnexpectedSuccess"
            case 38:
                return "MissingScheduleRecipe"
            case 39:
                return "ProviderClosed"
            case 40:
                return "ProviderCapacityFull"
            case 41:
                return "RuntimeStorageRefused"
            case 42:
                return "ProviderCountOverflow"
            case 43:
                return "ProviderWorkersInsufficient"
            case 44:
                return "NativeCompletionPanicked"
            case 45:
                return "PoolClosed"
            case 46:
                return "PoolCountOverflow"
            case 47:
                return "PoolLeaseEnded"
            case 48:
                return "PoolResourceDropped"
            case 49:
                return "PoolReleaseDriverDropped"
            case 50:
                return "PoolShutdownDriverDropped"
            case 51:
                return "CacheClosed"
            case 52:
                return "CacheShutdownDriverDropped"
            case 53:
                return "WeakCacheLoadConsumed"
            case 54:
                return "WeakCacheKeyDropped"
            case 55:
                return "StreamReaderStillOwned"
            case 56:
                return "InvalidRandomSample"
            case 57:
                return "SyncCallbackConsumed"
            case 58:
                return "TraceCountOverflow"
            case 59:
                return "FutureFactoryConsumed"
            case 60:
                return "ExternalIoFailure"
            case 61:
                return "InvalidUtf8"
            case 62:
                return "OrdinaryLoggingRoleUnavailable"
            case 63:
                return "PreparedLoggingRoleUnavailable"
            case 64:
                return "TracingRedactorUnavailable"
            case 65:
                return "TelemetryContextOwnerLost"
            case 66:
                return "InvalidConsoleChannel"
            case 67:
                return "HttpReadInterrupted"
            case 68:
                return "HttpReadsClosed"
            case 69:
                return "HttpConstructionCancelled"
            case 70:
                return "NativeChildFailed"
            case 71:
                return "ChildResultMissing"
            case 72:
                return "CleanupAllocationRootChanged"
            case 73:
                return "ScopeChildCompletionUnavailable"
            case _:
                return "Unknown"

    @staticmethod
    def from_name(
        name: StringSpan, omitted: UInt = 0, saturated: Bool = False
    ) -> Optional[Self]:
        if name != "CleanupOverflow" and (omitted != 0 or saturated):
            return None
        if name == "MissingEffectRecipe":
            return Self(unsafe_code=0, omitted=0, saturated=False)
        if name == "PreparedEnvironmentUnpublished":
            return Self(unsafe_code=1, omitted=0, saturated=False)
        if name == "PreparedEnvironmentAliasMismatch":
            return Self(unsafe_code=2, omitted=0, saturated=False)
        if name == "PreparedProviderHandoffRefused":
            return Self(unsafe_code=3, omitted=0, saturated=False)
        if name == "PreparedConstructionUnbound":
            return Self(unsafe_code=4, omitted=0, saturated=False)
        if name == "MissingInterpreterOutcome":
            return Self(unsafe_code=5, omitted=0, saturated=False)
        if name == "WorkflowConsumed":
            return Self(unsafe_code=6, omitted=0, saturated=False)
        if name == "BindingConsumed":
            return Self(unsafe_code=7, omitted=0, saturated=False)
        if name == "ResourceScopeEnded":
            return Self(unsafe_code=8, omitted=0, saturated=False)
        if name == "ResourceReleasedTwice":
            return Self(unsafe_code=9, omitted=0, saturated=False)
        if name == "ResourceBodyConsumed":
            return Self(unsafe_code=10, omitted=0, saturated=False)
        if name == "ScopeFinalizerConsumed":
            return Self(unsafe_code=11, omitted=0, saturated=False)
        if name == "ScopeRegistrationClosed":
            return Self(unsafe_code=12, omitted=0, saturated=False)
        if name == "ScopeOutcomeConsumed":
            return Self(unsafe_code=13, omitted=0, saturated=False)
        if name == "ScopeOwnerDropped":
            return Self(unsafe_code=14, omitted=0, saturated=False)
        if name == "ScopeCloseDriverDropped":
            return Self(unsafe_code=15, omitted=0, saturated=False)
        if name == "RunDriverDropped":
            return Self(unsafe_code=16, omitted=0, saturated=False)
        if name == "RunOutcomeConsumed":
            return Self(unsafe_code=17, omitted=0, saturated=False)
        if name == "ScheduledTaskDropped":
            return Self(unsafe_code=18, omitted=0, saturated=False)
        if name == "TaskSubmissionRejected":
            return Self(unsafe_code=19, omitted=0, saturated=False)
        if name == "FiberOutcomeConsumed":
            return Self(unsafe_code=20, omitted=0, saturated=False)
        if name == "FiberOutcomeShared":
            return Self(unsafe_code=21, omitted=0, saturated=False)
        if name == "FiberObservationOwnership":
            return Self(unsafe_code=22, omitted=0, saturated=False)
        if name == "ParallelResultMissing":
            return Self(unsafe_code=23, omitted=0, saturated=False)
        if name == "DeferredOutcomeConsumed":
            return Self(unsafe_code=24, omitted=0, saturated=False)
        if name == "DeferredOutcomeShared":
            return Self(unsafe_code=25, omitted=0, saturated=False)
        if name == "QueueOfferConsumed":
            return Self(unsafe_code=26, omitted=0, saturated=False)
        if name == "ScheduledJobDropped":
            return Self(unsafe_code=27, omitted=0, saturated=False)
        if name == "JobCallbackConsumed":
            return Self(unsafe_code=28, omitted=0, saturated=False)
        if name == "JobSubmissionRejected":
            return Self(unsafe_code=29, omitted=0, saturated=False)
        if name == "CleanupOverflow":
            return Self(unsafe_code=30, omitted=omitted, saturated=saturated)
        if name == "ClockDeadlineOverflow":
            return Self(unsafe_code=31, omitted=0, saturated=False)
        if name == "ScheduleCountOverflow":
            return Self(unsafe_code=32, omitted=0, saturated=False)
        if name == "InvalidSchedulePolicy":
            return Self(unsafe_code=33, omitted=0, saturated=False)
        if name == "StreamCollectionLimitExceeded":
            return Self(unsafe_code=34, omitted=0, saturated=False)
        if name == "StreamProducerSlotMissing":
            return Self(unsafe_code=35, omitted=0, saturated=False)
        if name == "StreamBufferValueMissing":
            return Self(unsafe_code=36, omitted=0, saturated=False)
        if name == "RequestResolverUnexpectedSuccess":
            return Self(unsafe_code=37, omitted=0, saturated=False)
        if name == "MissingScheduleRecipe":
            return Self(unsafe_code=38, omitted=0, saturated=False)
        if name == "ProviderClosed":
            return Self(unsafe_code=39, omitted=0, saturated=False)
        if name == "ProviderCapacityFull":
            return Self(unsafe_code=40, omitted=0, saturated=False)
        if name == "RuntimeStorageRefused":
            return Self(unsafe_code=41, omitted=0, saturated=False)
        if name == "ProviderCountOverflow":
            return Self(unsafe_code=42, omitted=0, saturated=False)
        if name == "ProviderWorkersInsufficient":
            return Self(unsafe_code=43, omitted=0, saturated=False)
        if name == "NativeCompletionPanicked":
            return Self(unsafe_code=44, omitted=0, saturated=False)
        if name == "PoolClosed":
            return Self(unsafe_code=45, omitted=0, saturated=False)
        if name == "PoolCountOverflow":
            return Self(unsafe_code=46, omitted=0, saturated=False)
        if name == "PoolLeaseEnded":
            return Self(unsafe_code=47, omitted=0, saturated=False)
        if name == "PoolResourceDropped":
            return Self(unsafe_code=48, omitted=0, saturated=False)
        if name == "PoolReleaseDriverDropped":
            return Self(unsafe_code=49, omitted=0, saturated=False)
        if name == "PoolShutdownDriverDropped":
            return Self(unsafe_code=50, omitted=0, saturated=False)
        if name == "CacheClosed":
            return Self(unsafe_code=51, omitted=0, saturated=False)
        if name == "CacheShutdownDriverDropped":
            return Self(unsafe_code=52, omitted=0, saturated=False)
        if name == "WeakCacheLoadConsumed":
            return Self(unsafe_code=53, omitted=0, saturated=False)
        if name == "WeakCacheKeyDropped":
            return Self(unsafe_code=54, omitted=0, saturated=False)
        if name == "StreamReaderStillOwned":
            return Self(unsafe_code=55, omitted=0, saturated=False)
        if name == "InvalidRandomSample":
            return Self(unsafe_code=56, omitted=0, saturated=False)
        if name == "SyncCallbackConsumed":
            return Self(unsafe_code=57, omitted=0, saturated=False)
        if name == "TraceCountOverflow":
            return Self(unsafe_code=58, omitted=0, saturated=False)
        if name == "FutureFactoryConsumed":
            return Self(unsafe_code=59, omitted=0, saturated=False)
        if name == "ExternalIoFailure":
            return Self(unsafe_code=60, omitted=0, saturated=False)
        if name == "InvalidUtf8":
            return Self(unsafe_code=61, omitted=0, saturated=False)
        if name == "OrdinaryLoggingRoleUnavailable":
            return Self(unsafe_code=62, omitted=0, saturated=False)
        if name == "PreparedLoggingRoleUnavailable":
            return Self(unsafe_code=63, omitted=0, saturated=False)
        if name == "TracingRedactorUnavailable":
            return Self(unsafe_code=64, omitted=0, saturated=False)
        if name == "TelemetryContextOwnerLost":
            return Self(unsafe_code=65, omitted=0, saturated=False)
        if name == "InvalidConsoleChannel":
            return Self(unsafe_code=66, omitted=0, saturated=False)
        if name == "HttpReadInterrupted":
            return Self(unsafe_code=67, omitted=0, saturated=False)
        if name == "HttpReadsClosed":
            return Self(unsafe_code=68, omitted=0, saturated=False)
        if name == "HttpConstructionCancelled":
            return Self(unsafe_code=69, omitted=0, saturated=False)
        if name == "NativeChildFailed":
            return Self(unsafe_code=70, omitted=0, saturated=False)
        if name == "ChildResultMissing":
            return Self(unsafe_code=71, omitted=0, saturated=False)
        if name == "CleanupAllocationRootChanged":
            return Self(unsafe_code=72, omitted=0, saturated=False)
        if name == "ScopeChildCompletionUnavailable":
            return Self(unsafe_code=73, omitted=0, saturated=False)
        return None

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.name())
        if self._unsafe_code == Self.CleanupOverflow._unsafe_code:
            writer.write(
                "(omitted=", self.omitted, ", saturated=", self.saturated, ")"
            )


@fieldwise_init
struct DefectKind(Equatable, ImplicitlyCopyable, Movable, Writable):
    var tag: Int
    var reason: Optional[LibraryDefect]
    comptime Custom = Self(0, None)
    comptime CallbackPanic = Self(1, None)

    @staticmethod
    def Library(reason: LibraryDefect) -> Self:
        return Self(2, reason)

    def __eq__(self, other: Self) -> Bool:
        return self.tag == other.tag and self.reason == other.reason

    def __ne__(self, other: Self) -> Bool:
        return not self == other

    def write_to(self, mut writer: Some[Writer]):
        match self.tag:
            case 0:
                writer.write("Custom")
            case 1:
                writer.write("CallbackPanic")
            case _:
                if case .some(reason) = self.reason:
                    writer.write("Library(", reason, ")")


@fieldwise_init
struct Utf8Diagnostic(Equatable, ImplicitlyCopyable, Movable, Writable):
    var valid_up_to: UInt
    var error_length: Optional[UInt]

    def __eq__(self, other: Self) -> Bool:
        return (
            self.valid_up_to == other.valid_up_to
            and self.error_length == other.error_length
        )

    def __ne__(self, other: Self) -> Bool:
        return not self == other

    @staticmethod
    def check(bytes: Span[mut=False, UInt8, _]) -> Optional[Self]:
        """Use stock validation and retain the full invalid/incomplete sequence facts.
        """
        var offset: Int
        try:
            _ = StringSpan(from_utf8=bytes)
            return None
        except error:
            offset = error.valid_up_to()
        var first = bytes[offset]
        var width = 1
        if first >= 0xC2 and first <= 0xDF:
            width = 2
        elif first >= 0xE0 and first <= 0xEF:
            width = 3
        elif first >= 0xF0 and first <= 0xF4:
            width = 4
        if width == 1:
            return Self(UInt(offset), UInt(1))
        for position in range(1, width):
            if position >= len(bytes) - offset:
                return Self(UInt(offset), None)
            var byte = bytes[offset + position]
            var valid = byte >= 0x80 and byte <= 0xBF
            if position == 1:
                if first == 0xE0:
                    valid = byte >= 0xA0 and byte <= 0xBF
                elif first == 0xED:
                    valid = byte >= 0x80 and byte <= 0x9F
                elif first == 0xF0:
                    valid = byte >= 0x90 and byte <= 0xBF
                elif first == 0xF4:
                    valid = byte >= 0x80 and byte <= 0x8F
            if not valid:
                return Self(UInt(offset), UInt(position))
        # Stock validation established an error at offset. All valid complete
        # sequences were accepted above, so this branch is an invalid lead.
        return Self(UInt(offset), UInt(1))

    def write_to(self, mut writer: Some[Writer]):
        if case .some(length) = self.error_length:
            writer.write(
                "invalid utf-8 sequence of ",
                length,
                " bytes from index ",
                self.valid_up_to,
            )
        else:
            writer.write(
                "incomplete utf-8 byte sequence from index ", self.valid_up_to
            )


struct _DiagnosticData(Movable, UnsafeAuditedCapture, Writer):
    var storage: Optional[BufferLease]
    var used: Int
    var write_failed: Bool
    var panic_truncated: Bool
    var panic_original_length: UInt
    var panic_summary: Bool
    var utf8: Optional[Utf8Diagnostic]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass  # The only payload is owned byte backing and its initialized length.

    def __init__(out self, var storage: Optional[BufferLease]):
        self.storage = storage^
        self.used = 0
        self.write_failed = False
        self.panic_truncated = False
        self.panic_original_length = 0
        self.panic_summary = False
        self.utf8 = None

    def capacity(self) -> Int:
        if case .some(storage) = self.storage:
            return len(storage)
        return 0

    def bytes(self) -> Span[mut=False, UInt8, origin_of(self)]:
        if self.used == 0:
            return Span[mut=False, UInt8, origin_of(self)]()
        return Span(
            unsafe_ptr=Pointer[UInt8, origin_of(self)](
                unsafe_from_address=self.storage.value().address()
            ),
            length=self.used,
        )

    def _unsafe_replace(mut self, text: Span[mut=False, UInt8, _]):
        """The exclusive reservation proved len(text) <= actual capacity."""
        if len(text) > 0:
            var output = Pointer[UInt8, MutUntrackedOrigin](
                unsafe_from_address=self.storage.value().address()
            )
            for index in range(len(text)):
                output[unsafe_offset=index] = text[index]
        self.used = len(text)

    def write_bytes(mut self, bytes: Span[mut=False, UInt8, _]):
        if self.write_failed:
            return
        if len(bytes) > self.capacity() - self.used:
            self.write_failed = True
            return
        if len(bytes) > 0:
            var pointer = Pointer[UInt8, MutUntrackedOrigin](
                unsafe_from_address=self.storage.value().address()
            )
            for index in range(len(bytes)):
                pointer[unsafe_offset=self.used + index] = bytes[index]
        self.used += len(bytes)

    def write_string(mut self, text: StringSpan):
        self.write_bytes(text.as_bytes())


@fieldwise_init
struct _StaticCustom(Movable):
    pass


@fieldwise_init
struct _CustomString(Movable):
    var text: RegionalText


@fieldwise_init
struct _CustomPrepared(Movable):
    var text: SharedPreparedBytes


@fieldwise_init
struct _CustomOwned(Movable):
    var text: SharedSlot[EncodingBytes]


@fieldwise_init
struct _PanicString(Movable):
    var text: RegionalText


@fieldwise_init
struct _PanicStatic(Movable):
    pass


@fieldwise_init
struct _PanicUnknown(Movable):
    pass


@fieldwise_init
struct _PanicCell(Movable):
    var cell: SharedSlot[_DiagnosticData]


@fieldwise_init
struct _Utf8Cell(Movable):
    var cell: SharedSlot[_DiagnosticData]


@fieldwise_init
struct _Utf8Prepared(Movable):
    var text: SharedPreparedBytes
    var error: Utf8Diagnostic


@fieldwise_init
struct _Utf8String(Movable):
    var text: RegionalText
    var error: Utf8Diagnostic


@fieldwise_init
struct _Library(Movable):
    var reason: LibraryDefect


@fieldwise_init
struct _Memory(Movable):
    var error: MemoryError


@fieldwise_init
struct _LibraryString(Movable):
    var reason: LibraryDefect
    var text: RegionalText


@fieldwise_init
struct _LibraryPrepared(Movable):
    var reason: LibraryDefect
    var text: SharedPreparedBytes


comptime _Cause = Variant[
    _StaticCustom,
    _CustomString,
    _CustomPrepared,
    _CustomOwned,
    _PanicString,
    _PanicStatic,
    _PanicUnknown,
    _PanicCell,
    _Utf8Cell,
    _Utf8Prepared,
    _Utf8String,
    _Library,
    _Memory,
    _LibraryString,
    _LibraryPrepared,
]


struct Defect(Equatable, Movable, UnsafeAuditedCapture, Writable):
    """Unexpected failure identity with exactly one owning diagnostic cause.

    The compatibility Int/StaticString constructor admits no storage. Dynamic
    text owners are supplied explicitly and never copied into an ambient heap.
    """

    var code: Int
    var diagnostic: StaticString
    var _unsafe_cause: _Cause

    @staticmethod
    @inline(.always)
    def audit_capture():
        # Every erased variant contains only fixed facts or owned immutable
        # text. No application payload or external borrow is erased.
        pass

    def __init__(out self, code: Int, diagnostic: StaticString = ""):
        self.code = code
        self.diagnostic = diagnostic
        self._unsafe_cause = _Cause(_StaticCustom())

    @staticmethod
    def static_message(message: StaticString) -> Self:
        return Self(0, message)

    @staticmethod
    def library(reason: LibraryDefect, *, code: Optional[Int] = None) -> Self:
        var result = Self(code.or_else(reason.code()), reason.message())
        result._unsafe_cause = _Cause(_Library(reason))
        return result^

    @staticmethod
    def from_memory(error: MemoryError) -> Self:
        var result = Self(
            error.code, "The selected memory refused ownership capture"
        )
        result._unsafe_cause = _Cause(_Memory(error.copy()))
        return result^

    @staticmethod
    def from_text(
        message: StringSpan, controls: PreparedMemory
    ) raises MemoryError -> Self:
        """Copy the complete UTF-8 payload into the selected region."""
        var result = Self(0)
        result._unsafe_cause = _Cause(
            _CustomString(RegionalText.from_text(message, controls))
        )
        return result^

    @staticmethod
    def from_string(
        var message: String, controls: PreparedMemory
    ) raises MemoryError -> Self:
        """Import a caller-owned native String into regional UTF-8 storage.

        The native input may already own ordinary allocation; only its bytes
        are retained, and the selected region funds their complete copy.
        """
        return Self.from_text(StringSpan(message), controls)

    @staticmethod
    def from_owned(
        var message: EncodingBytes, controls: PreparedMemory
    ) raises MemoryError -> Self:
        """Retain validated R-backed UTF-8 without copying its payload."""
        message.check_write()
        try:
            _ = StringSpan(from_utf8=message.as_slice())
        except:
            raise MemoryError(MemoryError.InvalidLayout)
        var reservation = controls.reserve[EncodingBytes]()
        var result = Self(0)
        result._unsafe_cause = _Cause(
            _CustomOwned(reservation^.initialize(message^).share())
        )
        return result^

    @staticmethod
    def from_prepared(
        var message: SharedPreparedBytes,
    ) raises UTF8Error -> Self:
        _ = StringSpan(from_utf8=message.as_span())
        var result = Self(0)
        result._unsafe_cause = _Cause(_CustomPrepared(message^))
        return result^

    @staticmethod
    def from_io(var message: SharedPreparedBytes) raises UTF8Error -> Self:
        _ = StringSpan(from_utf8=message.as_span())
        var result = Self(0)
        result._unsafe_cause = _Cause(
            _LibraryPrepared(LibraryDefect.ExternalIoFailure, message^)
        )
        return result^

    @staticmethod
    def from_io_text(var message: RegionalText) -> Self:
        """Transfer already regional I/O text without further admission."""
        var result = Self(0)
        result._unsafe_cause = _Cause(
            _LibraryString(LibraryDefect.ExternalIoFailure, message^)
        )
        return result^

    @staticmethod
    def from_io_string(
        var message: String, controls: PreparedMemory
    ) raises MemoryError -> Self:
        """Import native I/O text into the supplied regional storage."""
        return Self.from_io_text(
            RegionalText.from_text(StringSpan(message), controls)
        )

    @staticmethod
    def from_utf8(
        var message: SharedPreparedBytes, error: Utf8Diagnostic
    ) raises UTF8Error -> Self:
        _ = StringSpan(from_utf8=message.as_span())
        var result = Self(0)
        result._unsafe_cause = _Cause(_Utf8Prepared(message^, error))
        return result^

    @staticmethod
    def from_utf8_text(
        var message: RegionalText, error: Utf8Diagnostic
    ) -> Self:
        var result = Self(0)
        result._unsafe_cause = _Cause(_Utf8String(message^, error))
        return result^

    @staticmethod
    def from_utf8_string(
        var message: String,
        controls: PreparedMemory,
        error: Utf8Diagnostic,
    ) raises MemoryError -> Self:
        """Import native UTF-8 error text, preserving its full error facts."""
        return Self.from_utf8_text(
            RegionalText.from_text(StringSpan(message), controls), error
        )

    @staticmethod
    def panic_without_message() -> Self:
        var result = Self(0, "User callback panicked with a non-string payload")
        result._unsafe_cause = _Cause(_PanicUnknown())
        return result^

    @staticmethod
    def from_panic_text(
        message: StringSpan, controls: PreparedMemory
    ) raises MemoryError -> Self:
        var result = Self(0)
        result._unsafe_cause = _Cause(
            _PanicString(RegionalText.from_text(message, controls))
        )
        return result^

    @staticmethod
    def from_panic_string(
        var message: String, controls: PreparedMemory
    ) raises MemoryError -> Self:
        """Import native panic text, retaining only its regional UTF-8 copy."""
        return Self.from_panic_text(StringSpan(message), controls)

    @staticmethod
    def from_panic(
        var payload: String, controls: PreparedMemory
    ) raises MemoryError -> Self:
        return Self.from_panic_string(payload^, controls)

    @staticmethod
    def from_panic_static(message: StaticString) -> Self:
        var result = Self(0, message)
        result._unsafe_cause = _Cause(_PanicStatic())
        return result^

    @staticmethod
    def from_panic_non_string[T: Movable & Deinitable](var payload: T) -> Self:
        _ = payload^
        return Self.panic_without_message()

    @staticmethod
    def _unsafe_from_panic_cell(var cell: SharedSlot[_DiagnosticData]) -> Self:
        var result = Self(0)
        result._unsafe_cause = _Cause(_PanicCell(cell^))
        return result^

    @staticmethod
    def _unsafe_from_utf8_cell(var cell: SharedSlot[_DiagnosticData]) -> Self:
        var result = Self(0)
        result._unsafe_cause = _Cause(_Utf8Cell(cell^))
        return result^

    def kind(self) -> DefectKind:
        if self._unsafe_cause.isa[_Library]():
            return DefectKind.Library(self._unsafe_cause[_Library].reason)
        if self._unsafe_cause.isa[_Memory]():
            return DefectKind.Library(LibraryDefect.RuntimeStorageRefused)
        if self._unsafe_cause.isa[_LibraryString]():
            return DefectKind.Library(self._unsafe_cause[_LibraryString].reason)
        if self._unsafe_cause.isa[_LibraryPrepared]():
            return DefectKind.Library(
                self._unsafe_cause[_LibraryPrepared].reason
            )
        if (
            self._unsafe_cause.isa[_Utf8Cell]()
            or self._unsafe_cause.isa[_Utf8Prepared]()
            or self._unsafe_cause.isa[_Utf8String]()
        ):
            return DefectKind.Library(LibraryDefect.InvalidUtf8)
        if (
            self._unsafe_cause.isa[_PanicString]()
            or self._unsafe_cause.isa[_PanicStatic]()
            or self._unsafe_cause.isa[_PanicUnknown]()
            or self._unsafe_cause.isa[_PanicCell]()
        ):
            return DefectKind.CallbackPanic
        return DefectKind.Custom

    def _unsafe_text_view(
        self, bytes: Span[mut=False, UInt8, _]
    ) -> StringSpan[origin_of(self)]:
        """The bytes are immutable valid UTF-8 owned by self or static storage.
        """
        return StringSpan(
            unsafe_from_utf8=Span(
                unsafe_ptr=Pointer[UInt8, origin_of(self)](
                    unsafe_from_address=Int(bytes.unsafe_ptr())
                ),
                length=len(bytes),
            )
        )

    def message(self) -> StringSpan[origin_of(self)]:
        if self._unsafe_cause.isa[_CustomOwned]():
            return self._unsafe_text_view(
                self._unsafe_cause[_CustomOwned].text.value().as_slice()
            )
        if self._unsafe_cause.isa[_CustomString]():
            return self._unsafe_text_view(
                self._unsafe_cause[_CustomString].text.as_span()
            )
        if self._unsafe_cause.isa[_CustomPrepared]():
            return self._unsafe_text_view(
                self._unsafe_cause[_CustomPrepared].text.as_span()
            )
        if self._unsafe_cause.isa[_PanicString]():
            return self._unsafe_text_view(
                self._unsafe_cause[_PanicString].text.as_span()
            )
        if self._unsafe_cause.isa[_PanicCell]():
            ref data = self._unsafe_cause[_PanicCell].cell.value()
            if data.panic_summary:
                var summary: StaticString = (
                    "Panic message exceeded prepared diagnostic capacity"
                )
                return self._unsafe_text_view(summary.as_bytes())
            return self._unsafe_text_view(data.bytes())
        if self._unsafe_cause.isa[_Utf8Cell]():
            return self._unsafe_text_view(
                self._unsafe_cause[_Utf8Cell].cell.value().bytes()
            )
        if self._unsafe_cause.isa[_Utf8Prepared]():
            return self._unsafe_text_view(
                self._unsafe_cause[_Utf8Prepared].text.as_span()
            )
        if self._unsafe_cause.isa[_Utf8String]():
            return self._unsafe_text_view(
                self._unsafe_cause[_Utf8String].text.as_span()
            )
        if self._unsafe_cause.isa[_LibraryString]():
            return self._unsafe_text_view(
                self._unsafe_cause[_LibraryString].text.as_span()
            )
        if self._unsafe_cause.isa[_LibraryPrepared]():
            return self._unsafe_text_view(
                self._unsafe_cause[_LibraryPrepared].text.as_span()
            )
        return self._unsafe_text_view(self.diagnostic.as_bytes())

    def memory_error(self) -> Optional[MemoryError]:
        if self._unsafe_cause.isa[_Memory]():
            return self._unsafe_cause[_Memory].error.copy()
        return None

    def utf8_error(self) -> Optional[Utf8Diagnostic]:
        if self._unsafe_cause.isa[_Utf8Cell]():
            return self._unsafe_cause[_Utf8Cell].cell.value().utf8
        if self._unsafe_cause.isa[_Utf8Prepared]():
            return self._unsafe_cause[_Utf8Prepared].error
        if self._unsafe_cause.isa[_Utf8String]():
            return self._unsafe_cause[_Utf8String].error
        return None

    def panic_message_truncated(self) -> Bool:
        if self._unsafe_cause.isa[_PanicCell]():
            return self._unsafe_cause[_PanicCell].cell.value().panic_truncated
        return False

    def panic_original_length(self) -> Optional[UInt]:
        if self._unsafe_cause.isa[_PanicCell]():
            return (
                self._unsafe_cause[_PanicCell]
                .cell.value()
                .panic_original_length
            )
        if self._unsafe_cause.isa[_PanicString]():
            return UInt(len(self._unsafe_cause[_PanicString].text))
        if self._unsafe_cause.isa[_PanicStatic]():
            return UInt(self.diagnostic.byte_length())
        return None

    def try_clone(self) raises MemoryError -> Self:
        var result = Self(self.code, self.diagnostic)
        if self._unsafe_cause.isa[_CustomOwned]():
            result._unsafe_cause = _Cause(
                _CustomOwned(self._unsafe_cause[_CustomOwned].text.try_clone())
            )
        elif self._unsafe_cause.isa[_CustomString]():
            result._unsafe_cause = _Cause(
                _CustomString(
                    self._unsafe_cause[_CustomString].text.try_clone()
                )
            )
        elif self._unsafe_cause.isa[_CustomPrepared]():
            result._unsafe_cause = _Cause(
                _CustomPrepared(
                    self._unsafe_cause[_CustomPrepared].text.try_clone()
                )
            )
        elif self._unsafe_cause.isa[_PanicString]():
            result._unsafe_cause = _Cause(
                _PanicString(self._unsafe_cause[_PanicString].text.try_clone())
            )
        elif self._unsafe_cause.isa[_PanicStatic]():
            result._unsafe_cause = _Cause(_PanicStatic())
        elif self._unsafe_cause.isa[_PanicUnknown]():
            result._unsafe_cause = _Cause(_PanicUnknown())
        elif self._unsafe_cause.isa[_PanicCell]():
            result._unsafe_cause = _Cause(
                _PanicCell(self._unsafe_cause[_PanicCell].cell.try_clone())
            )
        elif self._unsafe_cause.isa[_Utf8Cell]():
            result._unsafe_cause = _Cause(
                _Utf8Cell(self._unsafe_cause[_Utf8Cell].cell.try_clone())
            )
        elif self._unsafe_cause.isa[_Utf8Prepared]():
            ref original = self._unsafe_cause[_Utf8Prepared]
            result._unsafe_cause = _Cause(
                _Utf8Prepared(original.text.try_clone(), original.error)
            )
        elif self._unsafe_cause.isa[_Utf8String]():
            ref original = self._unsafe_cause[_Utf8String]
            result._unsafe_cause = _Cause(
                _Utf8String(original.text.try_clone(), original.error)
            )
        elif self._unsafe_cause.isa[_Library]():
            result._unsafe_cause = _Cause(
                _Library(self._unsafe_cause[_Library].reason)
            )
        elif self._unsafe_cause.isa[_Memory]():
            result._unsafe_cause = _Cause(
                _Memory(self._unsafe_cause[_Memory].error.copy())
            )
        elif self._unsafe_cause.isa[_LibraryString]():
            ref original = self._unsafe_cause[_LibraryString]
            result._unsafe_cause = _Cause(
                _LibraryString(original.reason, original.text.try_clone())
            )
        elif self._unsafe_cause.isa[_LibraryPrepared]():
            ref original = self._unsafe_cause[_LibraryPrepared]
            result._unsafe_cause = _Cause(
                _LibraryPrepared(original.reason, original.text.try_clone())
            )
        return result^

    def __eq__(self, other: Self) -> Bool:
        if self.kind() != other.kind():
            return False
        if (
            self._unsafe_cause.isa[_PanicUnknown]()
            or other._unsafe_cause.isa[_PanicUnknown]()
        ):
            return (
                self._unsafe_cause.isa[_PanicUnknown]()
                and other._unsafe_cause.isa[_PanicUnknown]()
            )
        if (
            self._unsafe_cause.isa[_Memory]()
            or other._unsafe_cause.isa[_Memory]()
        ):
            if (
                not self._unsafe_cause.isa[_Memory]()
                or not other._unsafe_cause.isa[_Memory]()
            ):
                return False
            ref a = self._unsafe_cause[_Memory].error
            ref b = other._unsafe_cause[_Memory].error
            return (
                a.code == b.code
                and a.requested == b.requested
                and a.available == b.available
                and a.resource == b.resource
                and a.control == b.control
                and a.key == b.key
                and a.region == b.region
            )
        if (
            self._unsafe_cause.isa[_Library]()
            or other._unsafe_cause.isa[_Library]()
        ):
            return (
                self._unsafe_cause.isa[_Library]()
                and other._unsafe_cause.isa[_Library]()
            )
        if self.kind() == DefectKind.CallbackPanic:
            if (
                self._unsafe_cause.isa[_PanicCell]()
                and other._unsafe_cause.isa[_PanicCell]()
            ):
                ref a = self._unsafe_cause[_PanicCell].cell.value()
                ref b = other._unsafe_cause[_PanicCell].cell.value()
                return (
                    self.message() == other.message()
                    and a.panic_original_length == b.panic_original_length
                    and a.panic_truncated == b.panic_truncated
                    and a.panic_summary == b.panic_summary
                )
            return (
                not self.panic_message_truncated()
                and not other.panic_message_truncated()
                and self.message() == other.message()
            )
        if self.utf8_error() and other.utf8_error():
            return (
                self.message() == other.message()
                and self.utf8_error() == other.utf8_error()
            )
        return self.message() == other.message()

    def __ne__(self, other: Self) -> Bool:
        return not self == other

    def write_to(self, mut writer: Some[Writer]):
        writer.write("Defect(kind=", self.kind(), ", message=", self.message())
        if case .some(error) = self.memory_error():
            writer.write(", memory=", error)
        writer.write(")")


@fieldwise_init
struct PanicMessageOverflow(ImplicitlyCopyable, Movable):
    var code: Int
    comptime Summary = Self(0)
    comptime Utf8Prefix = Self(1)


@fieldwise_init
struct PreparedPanicConfig(ImplicitlyCopyable, Movable):
    var slots: Int
    var bytes_per_message: Int
    var overflow: PanicMessageOverflow


@fieldwise_init
struct PreparedPanicDemand(ImplicitlyCopyable, Movable):
    var region_payload: Int
    var startup_system_controls: Int
    var startup_system_requested_layout_estimate: Int


struct _DiagnosticCellRegion:
    pass


struct _DiagnosticTextRegion:
    pass


struct _DiagnosticHandlesRegion:
    pass


struct _DiagnosticRegistryRegion:
    pass


struct _DiagnosticRegistry(Movable):
    var gate: BlockingSpinLock
    var cells: PreparedValues[SlotPool[_DiagnosticData]]
    var overflow: PanicMessageOverflow

    def __init__(
        out self,
        var cells: PreparedValues[SlotPool[_DiagnosticData]],
        overflow: PanicMessageOverflow,
    ):
        self.gate = BlockingSpinLock()
        self.cells = cells^
        self.overflow = overflow


struct _TryDiagnosticGate[origin: MutOrigin](Movable):
    var pointer: Pointer[BlockingSpinLock, Self.origin]
    var acquired: Bool
    var owner: Int

    def __init__(out self, ref[Self.origin] gate: BlockingSpinLock):
        self.pointer = Pointer(to=gate)
        self.owner = Int(self.pointer)
        var expected = Int64(BlockingSpinLock.unlocked)
        self.acquired = gate.counter.compare_exchange[
            success_ordering=.acquire, failure_ordering=.relaxed
        ](expected, Int64(self.owner))

    def __deinit__(deinit self):
        if self.acquired:
            _ = self.pointer[].unlock(self.owner)


struct PreparedPanicPool(Movable, UnsafeAuditedCapture):
    """Independently retained cells prepared inside the supplied MemoryPlan."""

    var _unsafe_registry: SharedSlot[_DiagnosticRegistry]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass  # Fixed owning cells and immutable metadata, no user captures.

    def __init__(
        out self, *, var unsafe_registry: SharedSlot[_DiagnosticRegistry]
    ):
        self._unsafe_registry = unsafe_registry^

    @staticmethod
    def demand(
        config: PreparedPanicConfig,
    ) raises MemoryError -> PreparedPanicDemand:
        if (
            config.slots < 0
            or config.bytes_per_message < 0
            or config.overflow.code < 0
            or config.overflow.code > 1
        ):
            raise MemoryError(MemoryError.InvalidLayout)
        var total = Partition[_DiagnosticRegistryRegion](
            1, size_of[_DiagnosticRegistry]()
        ).storage_bytes()
        if config.slots == 0:
            return PreparedPanicDemand(total, 0, 0)
        if config.slots > 0:
            total = _checked_add(
                total,
                Partition[_DiagnosticHandlesRegion](
                    1,
                    _checked_mul(
                        config.slots, size_of[SlotPool[_DiagnosticData]]()
                    ),
                ).storage_bytes(),
            )
        var each = Partition[_DiagnosticCellRegion](
            1, size_of[_DiagnosticData]()
        ).storage_bytes()
        if config.bytes_per_message > 0:
            each = _checked_add(
                each,
                Partition[_DiagnosticTextRegion](
                    1, config.bytes_per_message
                ).storage_bytes(),
            )
        total = _checked_add(total, _checked_mul(config.slots, each))
        return PreparedPanicDemand(total, 0, 0)

    @staticmethod
    def prepare(
        plan: MemoryPlan, config: PreparedPanicConfig
    ) raises MemoryError -> Self:
        _ = Self.demand(config)
        var cells = PreparedValues[SlotPool[_DiagnosticData]].empty()
        if config.slots > 0:
            var handles = plan.partition(
                Partition[_DiagnosticHandlesRegion](
                    1,
                    _checked_mul(
                        config.slots, size_of[SlotPool[_DiagnosticData]]()
                    ),
                )
            )
            cells = PreparedValues[SlotPool[_DiagnosticData]](
                handles._memory, config.slots
            )
        for index in range(config.slots):
            _ = index
            var storage: Optional[BufferLease] = None
            if config.bytes_per_message > 0:
                var text = plan.partition(
                    Partition[_DiagnosticTextRegion](
                        1, config.bytes_per_message
                    )
                )
                storage = text._memory.allocate_bytes(config.bytes_per_message)
            var data: Optional[_DiagnosticData] = _DiagnosticData(storage^)

            def initialize(
                unused: Int,
            ) raises MemoryError {mut data} -> _DiagnosticData:
                _ = unused
                if not data:
                    raise MemoryError(MemoryError.UnsupportedRunContract)
                return data.take()

            var region = plan.partition(
                Partition[_DiagnosticCellRegion](1, size_of[_DiagnosticData]())
            )
            cells.append(region^.prepare_pool[_DiagnosticData](initialize))
        var controls = plan.partition(
            Partition[_DiagnosticRegistryRegion](
                1, size_of[_DiagnosticRegistry]()
            )
        )
        return Self(
            unsafe_registry=controls._memory.reserve[_DiagnosticRegistry]()
            .initialize(_DiagnosticRegistry(cells^, config.overflow))
            .share()
        )

    def capacity(self) -> Int:
        return len(self._unsafe_registry.value().cells)

    def try_clone(self) raises MemoryError -> Self:
        return Self(unsafe_registry=self._unsafe_registry.try_clone())

    def try_reserve(self) raises MemoryError -> PreparedPanicReservation:
        var registry = self._unsafe_registry._unsafe_mut_pointer()
        var result: Optional[PreparedPanicReservation] = None
        var refusal: Optional[MemoryError] = None
        with BlockingScopedLock(registry[].gate):
            for index in range(len(registry[].cells)):
                try:
                    var cell = registry[].cells._unsafe_at(index).try_checkout()
                    cell.value().used = 0
                    cell.value().write_failed = False
                    result = PreparedPanicReservation(
                        cell^, registry[].overflow
                    )
                    break
                except error:
                    if error.code != MemoryError.NoSlot:
                        refusal = error^
                        break
        _ = self._unsafe_registry
        if refusal:
            raise refusal.take()
        if result:
            return result.take()
        raise MemoryError(MemoryError.NoSlot)

    def try_reserve_group[
        N: Int
    ](self) raises MemoryError -> Array[Optional[PreparedPanicReservation], N]:
        comptime assert N >= 0, "reservation group size must be nonnegative"
        var reservations = Array[Optional[PreparedPanicReservation], N](
            fill_with=lambda (index: Int) -> Optional[
                PreparedPanicReservation
            ]: None
        )
        var registry = self._unsafe_registry._unsafe_mut_pointer()
        var gate_claim = _TryDiagnosticGate(registry[].gate)
        if not gate_claim.acquired:
            _ = gate_claim^
            _ = self._unsafe_registry
            raise MemoryError(MemoryError.Busy)
        var index = 0
        var busy = False
        var refusal: Optional[MemoryError] = None
        for target in range(N):
            var admitted = False
            while index < len(registry[].cells):
                var selected = index
                index += 1
                try:
                    var cell = (
                        registry[]
                        .cells._unsafe_at(selected)
                        .try_checkout_nonblocking()
                    )
                    cell.value().used = 0
                    cell.value().write_failed = False
                    reservations[target] = PreparedPanicReservation(
                        cell^, registry[].overflow
                    )
                    admitted = True
                    break
                except error:
                    if error.code == MemoryError.Busy:
                        busy = True
                    elif error.code != MemoryError.NoSlot:
                        refusal = error^
                        break
            if refusal:
                break
            if not admitted:
                refusal = MemoryError(
                    MemoryError.Busy if busy else MemoryError.NoSlot
                )
                break
        _ = gate_claim^
        _ = self._unsafe_registry
        if refusal:
            _ = reservations^
            raise refusal.take()
        return reservations^


@fieldwise_init
struct PreparedPanicReservation(Movable, UnsafeAuditedCapture):
    var _unsafe_cell: PoolLease[_DiagnosticData]
    var _overflow: PanicMessageOverflow

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def _take_cell(deinit self) -> PoolLease[_DiagnosticData]:
        return self._unsafe_cell^

    def capture_borrowed(deinit self, text: StringSpan) -> Defect:
        var capacity = self._unsafe_cell.value().capacity()
        var length = text.byte_length()
        var truncated = length > capacity
        var summary = (
            truncated
            and self._overflow.code == PanicMessageOverflow.Summary.code
        )
        var end = min(length, capacity)
        while not text.is_codepoint_boundary(end):
            end -= 1
        if not summary:
            var bytes = text.as_bytes()
            self._unsafe_cell.value()._unsafe_replace(
                Span(unsafe_ptr=bytes.unsafe_ptr(), length=end)
            )
        self._unsafe_cell.value().panic_truncated = truncated
        self._unsafe_cell.value().panic_original_length = UInt(length)
        self._unsafe_cell.value().panic_summary = summary
        self._unsafe_cell.value().utf8 = None
        return Defect._unsafe_from_panic_cell(self._unsafe_cell^.share())

    def capture_borrowed_payload[
        T: Movable & Deinitable
    ](deinit self, payload: T) -> Defect:
        comptime if case == String = T:
            # The selected branch proves the pointee is exactly String;
            # preserve its borrow without copying its ordinary allocation.
            ref text = Pointer(to=payload).unsafe_bitcast[String]()[]
            return self^.capture_borrowed(StringSpan(text))
        elif case == StaticString = T:
            ref text = Pointer(to=payload).unsafe_bitcast[StaticString]()[]
            return self^.capture_borrowed(text)
        else:
            return Defect.panic_without_message()

    def capture[T: Movable & Deinitable](deinit self, var payload: T) -> Defect:
        var result = self^.capture_borrowed_payload(payload)
        _ = payload^
        return result^


def _decimal_width(value: UInt) -> Int:
    var remaining = value
    var width = 1
    while remaining >= 10:
        remaining //= 10
        width += 1
    return width


struct PreparedUtf8DiagnosticPool(Movable, UnsafeAuditedCapture):
    var _unsafe_pool: PreparedPanicPool

    @staticmethod
    @inline(.always)
    def audit_capture():
        PreparedPanicPool.audit_capture()

    def __init__(out self, *, var unsafe_pool: PreparedPanicPool):
        self._unsafe_pool = unsafe_pool^

    @staticmethod
    def message_capacity() -> Int:
        comptime prefix: StaticString = "invalid utf-8 sequence of "
        comptime middle: StaticString = " bytes from index "
        comptime incomplete: StaticString = (
            "incomplete utf-8 byte sequence from index "
        )
        var digits = _decimal_width(UInt.max)
        return max(
            prefix.byte_length() + digits + middle.byte_length() + digits,
            incomplete.byte_length() + digits,
        )

    @staticmethod
    def storage_bytes(count: Int) raises MemoryError -> Int:
        return PreparedPanicPool.demand(
            PreparedPanicConfig(
                count, Self.message_capacity(), PanicMessageOverflow.Summary
            )
        ).region_payload

    @staticmethod
    def prepare(plan: MemoryPlan, count: Int) raises MemoryError -> Self:
        return Self(
            unsafe_pool=PreparedPanicPool.prepare(
                plan,
                PreparedPanicConfig(
                    count, Self.message_capacity(), PanicMessageOverflow.Summary
                ),
            )
        )

    def try_clone(self) raises MemoryError -> Self:
        return Self(unsafe_pool=self._unsafe_pool.try_clone())

    def capacity(self) -> Int:
        return self._unsafe_pool.capacity()

    def try_reserve(
        self,
    ) raises MemoryError -> PreparedUtf8DiagnosticReservation:
        var reservation = self._unsafe_pool.try_reserve()
        return PreparedUtf8DiagnosticReservation(reservation^._take_cell())


@fieldwise_init
struct PreparedUtf8DiagnosticReservation(Movable, UnsafeAuditedCapture):
    var _unsafe_cell: PoolLease[_DiagnosticData]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def capture(
        deinit self, error: Utf8Diagnostic
    ) raises MemoryError -> Defect:
        self._unsafe_cell.value().used = 0
        self._unsafe_cell.value().write_failed = False
        self._unsafe_cell.value().write(error)
        if self._unsafe_cell.value().write_failed:
            raise MemoryError(MemoryError.UnsupportedRunContract)
        self._unsafe_cell.value().utf8 = error
        return Defect._unsafe_from_utf8_cell(self._unsafe_cell^.share())
