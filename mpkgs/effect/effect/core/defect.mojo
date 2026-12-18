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


enum LibraryDefectCode(
    Copyable,
    Equatable,
    ImplicitlyCopyable,
    Movable,
    UnsafeAuditedCapture,
    Writable,
):
    case MissingEffectRecipe
    case PreparedEnvironmentUnpublished
    case PreparedEnvironmentAliasMismatch
    case PreparedProviderHandoffRefused
    case PreparedConstructionUnbound
    case MissingInterpreterOutcome
    case WorkflowConsumed
    case BindingConsumed
    case ResourceScopeEnded
    case ResourceReleasedTwice
    case ResourceBodyConsumed
    case ScopeFinalizerConsumed
    case ScopeRegistrationClosed
    case ScopeOutcomeConsumed
    case ScopeOwnerDropped
    case ScopeCloseDriverDropped
    case RunDriverDropped
    case RunOutcomeConsumed
    case ScheduledTaskDropped
    case TaskSubmissionRejected
    case FiberOutcomeConsumed
    case FiberOutcomeShared
    case FiberObservationOwnership
    case ParallelResultMissing
    case DeferredOutcomeConsumed
    case DeferredOutcomeShared
    case QueueOfferConsumed
    case ScheduledJobDropped
    case JobCallbackConsumed
    case JobSubmissionRejected
    case CleanupOverflow
    case ClockDeadlineOverflow
    case ScheduleCountOverflow
    case InvalidSchedulePolicy
    case StreamCollectionLimitExceeded
    case StreamProducerSlotMissing
    case StreamBufferValueMissing
    case RequestResolverUnexpectedSuccess
    case MissingScheduleRecipe
    case ProviderClosed
    case ProviderCapacityFull
    case RuntimeStorageRefused
    case ProviderCountOverflow
    case ProviderWorkersInsufficient
    case NativeCompletionPanicked
    case PoolClosed
    case PoolCountOverflow
    case PoolLeaseEnded
    case PoolResourceDropped
    case PoolReleaseDriverDropped
    case PoolShutdownDriverDropped
    case CacheClosed
    case CacheShutdownDriverDropped
    case WeakCacheLoadConsumed
    case WeakCacheKeyDropped
    case StreamReaderStillOwned
    case InvalidRandomSample
    case SyncCallbackConsumed
    case TraceCountOverflow
    case FutureFactoryConsumed
    case ExternalIoFailure
    case InvalidUtf8
    case OrdinaryLoggingRoleUnavailable
    case PreparedLoggingRoleUnavailable
    case TracingRedactorUnavailable
    case TelemetryContextOwnerLost
    case InvalidConsoleChannel
    case HttpReadInterrupted
    case HttpReadsClosed
    case HttpConstructionCancelled
    case NativeChildFailed
    case ChildResultMissing
    case CleanupAllocationRootChanged
    case ScopeChildCompletionUnavailable

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass


struct LibraryDefect(Equatable, ImplicitlyCopyable, Movable, Writable):
    var _code: LibraryDefectCode
    var omitted: UInt
    var saturated: Bool

    def __init__(
        out self,
        *,
        code: LibraryDefectCode,
        omitted: UInt = 0,
        saturated: Bool = False,
    ):
        self._code = code
        self.omitted = omitted
        self.saturated = saturated

    comptime MissingEffectRecipe = Self(code=.MissingEffectRecipe)
    comptime PreparedEnvironmentUnpublished = Self(
        code=.PreparedEnvironmentUnpublished
    )
    comptime PreparedEnvironmentAliasMismatch = Self(
        code=.PreparedEnvironmentAliasMismatch
    )
    comptime PreparedProviderHandoffRefused = Self(
        code=.PreparedProviderHandoffRefused
    )
    comptime PreparedConstructionUnbound = Self(
        code=.PreparedConstructionUnbound
    )
    comptime MissingInterpreterOutcome = Self(code=.MissingInterpreterOutcome)
    comptime WorkflowConsumed = Self(code=.WorkflowConsumed)
    comptime BindingConsumed = Self(code=.BindingConsumed)
    comptime ResourceScopeEnded = Self(code=.ResourceScopeEnded)
    comptime ResourceReleasedTwice = Self(code=.ResourceReleasedTwice)
    comptime ResourceBodyConsumed = Self(code=.ResourceBodyConsumed)
    comptime ScopeFinalizerConsumed = Self(code=.ScopeFinalizerConsumed)
    comptime ScopeRegistrationClosed = Self(code=.ScopeRegistrationClosed)
    comptime ScopeOutcomeConsumed = Self(code=.ScopeOutcomeConsumed)
    comptime ScopeOwnerDropped = Self(code=.ScopeOwnerDropped)
    comptime ScopeCloseDriverDropped = Self(code=.ScopeCloseDriverDropped)
    comptime RunDriverDropped = Self(code=.RunDriverDropped)
    comptime RunOutcomeConsumed = Self(code=.RunOutcomeConsumed)
    comptime ScheduledTaskDropped = Self(code=.ScheduledTaskDropped)
    comptime TaskSubmissionRejected = Self(code=.TaskSubmissionRejected)
    comptime FiberOutcomeConsumed = Self(code=.FiberOutcomeConsumed)
    comptime FiberOutcomeShared = Self(code=.FiberOutcomeShared)
    comptime FiberObservationOwnership = Self(code=.FiberObservationOwnership)
    comptime ParallelResultMissing = Self(code=.ParallelResultMissing)
    comptime DeferredOutcomeConsumed = Self(code=.DeferredOutcomeConsumed)
    comptime DeferredOutcomeShared = Self(code=.DeferredOutcomeShared)
    comptime QueueOfferConsumed = Self(code=.QueueOfferConsumed)
    comptime ScheduledJobDropped = Self(code=.ScheduledJobDropped)
    comptime JobCallbackConsumed = Self(code=.JobCallbackConsumed)
    comptime JobSubmissionRejected = Self(code=.JobSubmissionRejected)
    comptime CleanupOverflow = Self(code=.CleanupOverflow)
    comptime ClockDeadlineOverflow = Self(code=.ClockDeadlineOverflow)
    comptime ScheduleCountOverflow = Self(code=.ScheduleCountOverflow)
    comptime InvalidSchedulePolicy = Self(code=.InvalidSchedulePolicy)
    comptime StreamCollectionLimitExceeded = Self(
        code=.StreamCollectionLimitExceeded
    )
    comptime StreamProducerSlotMissing = Self(code=.StreamProducerSlotMissing)
    comptime StreamBufferValueMissing = Self(code=.StreamBufferValueMissing)
    comptime RequestResolverUnexpectedSuccess = Self(
        code=.RequestResolverUnexpectedSuccess
    )
    comptime MissingScheduleRecipe = Self(code=.MissingScheduleRecipe)
    comptime ProviderClosed = Self(code=.ProviderClosed)
    comptime ProviderCapacityFull = Self(code=.ProviderCapacityFull)
    comptime RuntimeStorageRefused = Self(code=.RuntimeStorageRefused)
    comptime ProviderCountOverflow = Self(code=.ProviderCountOverflow)
    comptime ProviderWorkersInsufficient = Self(
        code=.ProviderWorkersInsufficient
    )
    comptime NativeCompletionPanicked = Self(code=.NativeCompletionPanicked)
    comptime PoolClosed = Self(code=.PoolClosed)
    comptime PoolCountOverflow = Self(code=.PoolCountOverflow)
    comptime PoolLeaseEnded = Self(code=.PoolLeaseEnded)
    comptime PoolResourceDropped = Self(code=.PoolResourceDropped)
    comptime PoolReleaseDriverDropped = Self(code=.PoolReleaseDriverDropped)
    comptime PoolShutdownDriverDropped = Self(code=.PoolShutdownDriverDropped)
    comptime CacheClosed = Self(code=.CacheClosed)
    comptime CacheShutdownDriverDropped = Self(code=.CacheShutdownDriverDropped)
    comptime WeakCacheLoadConsumed = Self(code=.WeakCacheLoadConsumed)
    comptime WeakCacheKeyDropped = Self(code=.WeakCacheKeyDropped)
    comptime StreamReaderStillOwned = Self(code=.StreamReaderStillOwned)
    comptime InvalidRandomSample = Self(code=.InvalidRandomSample)
    comptime SyncCallbackConsumed = Self(code=.SyncCallbackConsumed)
    comptime TraceCountOverflow = Self(code=.TraceCountOverflow)
    comptime FutureFactoryConsumed = Self(code=.FutureFactoryConsumed)
    comptime ExternalIoFailure = Self(code=.ExternalIoFailure)
    comptime InvalidUtf8 = Self(code=.InvalidUtf8)
    comptime OrdinaryLoggingRoleUnavailable = Self(
        code=.OrdinaryLoggingRoleUnavailable
    )
    comptime PreparedLoggingRoleUnavailable = Self(
        code=.PreparedLoggingRoleUnavailable
    )
    comptime TracingRedactorUnavailable = Self(code=.TracingRedactorUnavailable)
    comptime TelemetryContextOwnerLost = Self(code=.TelemetryContextOwnerLost)
    comptime InvalidConsoleChannel = Self(code=.InvalidConsoleChannel)
    comptime HttpReadInterrupted = Self(code=.HttpReadInterrupted)
    comptime HttpReadsClosed = Self(code=.HttpReadsClosed)
    comptime HttpConstructionCancelled = Self(code=.HttpConstructionCancelled)
    comptime NativeChildFailed = Self(code=.NativeChildFailed)
    comptime ChildResultMissing = Self(code=.ChildResultMissing)
    comptime CleanupAllocationRootChanged = Self(
        code=.CleanupAllocationRootChanged
    )
    comptime ScopeChildCompletionUnavailable = Self(
        code=.ScopeChildCompletionUnavailable
    )

    def variant(self) -> LibraryDefectCode:
        return self._code

    def code(self) -> Int:
        match self._code:
            case .MissingEffectRecipe:
                return 0
            case .PreparedEnvironmentUnpublished:
                return 1
            case .PreparedEnvironmentAliasMismatch:
                return 2
            case .PreparedProviderHandoffRefused:
                return 3
            case .PreparedConstructionUnbound:
                return 4
            case .MissingInterpreterOutcome:
                return 5
            case .WorkflowConsumed:
                return 6
            case .BindingConsumed:
                return 7
            case .ResourceScopeEnded:
                return 8
            case .ResourceReleasedTwice:
                return 9
            case .ResourceBodyConsumed:
                return 10
            case .ScopeFinalizerConsumed:
                return 11
            case .ScopeRegistrationClosed:
                return 12
            case .ScopeOutcomeConsumed:
                return 13
            case .ScopeOwnerDropped:
                return 14
            case .ScopeCloseDriverDropped:
                return 15
            case .RunDriverDropped:
                return 16
            case .RunOutcomeConsumed:
                return 17
            case .ScheduledTaskDropped:
                return 18
            case .TaskSubmissionRejected:
                return 19
            case .FiberOutcomeConsumed:
                return 20
            case .FiberOutcomeShared:
                return 21
            case .FiberObservationOwnership:
                return 22
            case .ParallelResultMissing:
                return 23
            case .DeferredOutcomeConsumed:
                return 24
            case .DeferredOutcomeShared:
                return 25
            case .QueueOfferConsumed:
                return 26
            case .ScheduledJobDropped:
                return 27
            case .JobCallbackConsumed:
                return 28
            case .JobSubmissionRejected:
                return 29
            case .CleanupOverflow:
                return 30
            case .ClockDeadlineOverflow:
                return 31
            case .ScheduleCountOverflow:
                return 32
            case .InvalidSchedulePolicy:
                return 33
            case .StreamCollectionLimitExceeded:
                return 34
            case .StreamProducerSlotMissing:
                return 35
            case .StreamBufferValueMissing:
                return 36
            case .RequestResolverUnexpectedSuccess:
                return 37
            case .MissingScheduleRecipe:
                return 38
            case .ProviderClosed:
                return 39
            case .ProviderCapacityFull:
                return 40
            case .RuntimeStorageRefused:
                return 41
            case .ProviderCountOverflow:
                return 42
            case .ProviderWorkersInsufficient:
                return 43
            case .NativeCompletionPanicked:
                return 44
            case .PoolClosed:
                return 45
            case .PoolCountOverflow:
                return 46
            case .PoolLeaseEnded:
                return 47
            case .PoolResourceDropped:
                return 48
            case .PoolReleaseDriverDropped:
                return 49
            case .PoolShutdownDriverDropped:
                return 50
            case .CacheClosed:
                return 51
            case .CacheShutdownDriverDropped:
                return 52
            case .WeakCacheLoadConsumed:
                return 53
            case .WeakCacheKeyDropped:
                return 54
            case .StreamReaderStillOwned:
                return 55
            case .InvalidRandomSample:
                return 56
            case .SyncCallbackConsumed:
                return 57
            case .TraceCountOverflow:
                return 58
            case .FutureFactoryConsumed:
                return 59
            case .ExternalIoFailure:
                return 60
            case .InvalidUtf8:
                return 61
            case .OrdinaryLoggingRoleUnavailable:
                return 62
            case .PreparedLoggingRoleUnavailable:
                return 63
            case .TracingRedactorUnavailable:
                return 64
            case .TelemetryContextOwnerLost:
                return 65
            case .InvalidConsoleChannel:
                return 66
            case .HttpReadInterrupted:
                return 67
            case .HttpReadsClosed:
                return 68
            case .HttpConstructionCancelled:
                return 69
            case .NativeChildFailed:
                return 70
            case .ChildResultMissing:
                return 71
            case .CleanupAllocationRootChanged:
                return 72
            case .ScopeChildCompletionUnavailable:
                return 73

    @staticmethod
    def cleanup_overflow(omitted: UInt, saturated: Bool) -> Self:
        return Self(
            code=.CleanupOverflow,
            omitted=omitted,
            saturated=saturated,
        )

    def __eq__(self, other: Self) -> Bool:
        return (
            self._code == other._code
            and self.omitted == other.omitted
            and self.saturated == other.saturated
        )

    def __ne__(self, other: Self) -> Bool:
        return not self == other

    def message(self) -> StaticString:
        match self._code:
            case .MissingEffectRecipe:
                return "Missing Effect recipe"
            case .PreparedEnvironmentUnpublished:
                return "Prepared environment has not been published"
            case .PreparedEnvironmentAliasMismatch:
                return "Prepared environment alias type mismatch"
            case .PreparedProviderHandoffRefused:
                return "Prepared provider handoff invariant violated"
            case .PreparedConstructionUnbound:
                return "Prepared construction invariant violated"
            case .MissingInterpreterOutcome:
                return "Interpreter completed without an outcome"
            case .WorkflowConsumed:
                return "Workflow was consumed"
            case .BindingConsumed:
                return "Binding was consumed"
            case .ResourceScopeEnded:
                return "Resource scope has ended"
            case .ResourceReleasedTwice:
                return "Resource released twice"
            case .ResourceBodyConsumed:
                return "Resource body was consumed"
            case .ScopeFinalizerConsumed:
                return "Scope finalizer consumed"
            case .ScopeRegistrationClosed:
                return "Cannot register in a closing or closed scope"
            case .ScopeOutcomeConsumed:
                return "Scope cleanup outcome already consumed"
            case .ScopeOwnerDropped:
                return "Scope owner dropped before closing"
            case .ScopeCloseDriverDropped:
                return "Scope close driver dropped before settlement"
            case .RunDriverDropped:
                return "Owned run driver dropped before settlement"
            case .RunOutcomeConsumed:
                return "Owned run outcome already consumed"
            case .ScheduledTaskDropped:
                return "Scheduled task dropped before settlement"
            case .TaskSubmissionRejected:
                return "Task submission rejected by its provider"
            case .FiberOutcomeConsumed:
                return "Fiber outcome already consumed by an observer or scope"
            case .FiberOutcomeShared:
                return "Fiber outcome still has shared owners"
            case .FiberObservationOwnership:
                return "Fiber observation ownership transition was invalid"
            case .ParallelResultMissing:
                return "Parallel result slot was missing or already filled"
            case .DeferredOutcomeConsumed:
                return "Deferred outcome already consumed by an observer"
            case .DeferredOutcomeShared:
                return "Deferred outcome still has shared owners"
            case .QueueOfferConsumed:
                return "Owned queue offer candidate already consumed"
            case .ScheduledJobDropped:
                return "Scheduled worker job dropped before settlement"
            case .JobCallbackConsumed:
                return "Owned worker callback already consumed"
            case .JobSubmissionRejected:
                return "Worker job submission rejected by its provider"
            case .CleanupOverflow:
                return "Cleanup failures exceeded reserved capacity"
            case .ClockDeadlineOverflow:
                return "Clock deadline exceeds its representable time range"
            case .ScheduleCountOverflow:
                return "Schedule recurrence count overflowed"
            case .InvalidSchedulePolicy:
                return "Schedule policy is invalid"
            case .StreamCollectionLimitExceeded:
                return "Stream exceeded the caller's collection limit"
            case .StreamProducerSlotMissing:
                return "Stream producer slot was missing during observation"
            case .StreamBufferValueMissing:
                return "Stream buffer value was missing during admission"
            case .RequestResolverUnexpectedSuccess:
                return "Failure-only request conversion received success"
            case .MissingScheduleRecipe:
                return "Schedule recipe was missing"
            case .ProviderClosed:
                return "Provider admission is closed"
            case .ProviderCapacityFull:
                return "Provider admission capacity is full"
            case .RuntimeStorageRefused:
                return "The selected run storage refused interpreter admission"
            case .ProviderCountOverflow:
                return "Provider operation count overflowed"
            case .ProviderWorkersInsufficient:
                return "Provider has insufficient independent workers"
            case .NativeCompletionPanicked:
                return "Native completion callback panicked"
            case .PoolClosed:
                return "Pool is closed"
            case .PoolCountOverflow:
                return "Pool resource count overflowed"
            case .PoolLeaseEnded:
                return "Pool lease has ended"
            case .PoolResourceDropped:
                return "Pool resource dropped without awaited disposal"
            case .PoolReleaseDriverDropped:
                return "Pool release driver dropped before settlement"
            case .PoolShutdownDriverDropped:
                return "Pool shutdown driver dropped before settlement"
            case .CacheClosed:
                return "Cache is closed"
            case .CacheShutdownDriverDropped:
                return "Cache shutdown driver dropped before settlement"
            case .WeakCacheLoadConsumed:
                return "Weak cache miss loader already consumed"
            case .WeakCacheKeyDropped:
                return "Weak cache key no longer has an owner"
            case .StreamReaderStillOwned:
                return "Async stream reader is still owned during release"
            case .InvalidRandomSample:
                return "Random sample is outside the unit interval"
            case .SyncCallbackConsumed:
                return "Owned synchronous callback already consumed"
            case .TraceCountOverflow:
                return "Tracer span count overflowed"
            case .FutureFactoryConsumed:
                return "Owned future factory already consumed"
            case .ExternalIoFailure:
                return "An external I/O operation failed"
            case .InvalidUtf8:
                return "Input is not valid UTF-8"
            case .OrdinaryLoggingRoleUnavailable:
                return "Ordinary logging role unavailable"
            case .PreparedLoggingRoleUnavailable:
                return "Prepared logging role unavailable"
            case .TracingRedactorUnavailable:
                return "Tracing redactor unavailable"
            case .TelemetryContextOwnerLost:
                return "Telemetry context owner lost"
            case .InvalidConsoleChannel:
                return "Invalid console channel"
            case .HttpReadInterrupted:
                return "HTTP read interrupted"
            case .HttpReadsClosed:
                return "HTTP reads closed"
            case .HttpConstructionCancelled:
                return "HTTP construction cancelled"
            case .NativeChildFailed:
                return "Native Effect child failed"
            case .ChildResultMissing:
                return "Effect child result missing"
            case .CleanupAllocationRootChanged:
                return "Cleanup allocation root changed"
            case .ScopeChildCompletionUnavailable:
                return "Scope child completion unavailable"

    def name(self) -> StaticString:
        match self._code:
            case .MissingEffectRecipe:
                return "MissingEffectRecipe"
            case .PreparedEnvironmentUnpublished:
                return "PreparedEnvironmentUnpublished"
            case .PreparedEnvironmentAliasMismatch:
                return "PreparedEnvironmentAliasMismatch"
            case .PreparedProviderHandoffRefused:
                return "PreparedProviderHandoffRefused"
            case .PreparedConstructionUnbound:
                return "PreparedConstructionUnbound"
            case .MissingInterpreterOutcome:
                return "MissingInterpreterOutcome"
            case .WorkflowConsumed:
                return "WorkflowConsumed"
            case .BindingConsumed:
                return "BindingConsumed"
            case .ResourceScopeEnded:
                return "ResourceScopeEnded"
            case .ResourceReleasedTwice:
                return "ResourceReleasedTwice"
            case .ResourceBodyConsumed:
                return "ResourceBodyConsumed"
            case .ScopeFinalizerConsumed:
                return "ScopeFinalizerConsumed"
            case .ScopeRegistrationClosed:
                return "ScopeRegistrationClosed"
            case .ScopeOutcomeConsumed:
                return "ScopeOutcomeConsumed"
            case .ScopeOwnerDropped:
                return "ScopeOwnerDropped"
            case .ScopeCloseDriverDropped:
                return "ScopeCloseDriverDropped"
            case .RunDriverDropped:
                return "RunDriverDropped"
            case .RunOutcomeConsumed:
                return "RunOutcomeConsumed"
            case .ScheduledTaskDropped:
                return "ScheduledTaskDropped"
            case .TaskSubmissionRejected:
                return "TaskSubmissionRejected"
            case .FiberOutcomeConsumed:
                return "FiberOutcomeConsumed"
            case .FiberOutcomeShared:
                return "FiberOutcomeShared"
            case .FiberObservationOwnership:
                return "FiberObservationOwnership"
            case .ParallelResultMissing:
                return "ParallelResultMissing"
            case .DeferredOutcomeConsumed:
                return "DeferredOutcomeConsumed"
            case .DeferredOutcomeShared:
                return "DeferredOutcomeShared"
            case .QueueOfferConsumed:
                return "QueueOfferConsumed"
            case .ScheduledJobDropped:
                return "ScheduledJobDropped"
            case .JobCallbackConsumed:
                return "JobCallbackConsumed"
            case .JobSubmissionRejected:
                return "JobSubmissionRejected"
            case .CleanupOverflow:
                return "CleanupOverflow"
            case .ClockDeadlineOverflow:
                return "ClockDeadlineOverflow"
            case .ScheduleCountOverflow:
                return "ScheduleCountOverflow"
            case .InvalidSchedulePolicy:
                return "InvalidSchedulePolicy"
            case .StreamCollectionLimitExceeded:
                return "StreamCollectionLimitExceeded"
            case .StreamProducerSlotMissing:
                return "StreamProducerSlotMissing"
            case .StreamBufferValueMissing:
                return "StreamBufferValueMissing"
            case .RequestResolverUnexpectedSuccess:
                return "RequestResolverUnexpectedSuccess"
            case .MissingScheduleRecipe:
                return "MissingScheduleRecipe"
            case .ProviderClosed:
                return "ProviderClosed"
            case .ProviderCapacityFull:
                return "ProviderCapacityFull"
            case .RuntimeStorageRefused:
                return "RuntimeStorageRefused"
            case .ProviderCountOverflow:
                return "ProviderCountOverflow"
            case .ProviderWorkersInsufficient:
                return "ProviderWorkersInsufficient"
            case .NativeCompletionPanicked:
                return "NativeCompletionPanicked"
            case .PoolClosed:
                return "PoolClosed"
            case .PoolCountOverflow:
                return "PoolCountOverflow"
            case .PoolLeaseEnded:
                return "PoolLeaseEnded"
            case .PoolResourceDropped:
                return "PoolResourceDropped"
            case .PoolReleaseDriverDropped:
                return "PoolReleaseDriverDropped"
            case .PoolShutdownDriverDropped:
                return "PoolShutdownDriverDropped"
            case .CacheClosed:
                return "CacheClosed"
            case .CacheShutdownDriverDropped:
                return "CacheShutdownDriverDropped"
            case .WeakCacheLoadConsumed:
                return "WeakCacheLoadConsumed"
            case .WeakCacheKeyDropped:
                return "WeakCacheKeyDropped"
            case .StreamReaderStillOwned:
                return "StreamReaderStillOwned"
            case .InvalidRandomSample:
                return "InvalidRandomSample"
            case .SyncCallbackConsumed:
                return "SyncCallbackConsumed"
            case .TraceCountOverflow:
                return "TraceCountOverflow"
            case .FutureFactoryConsumed:
                return "FutureFactoryConsumed"
            case .ExternalIoFailure:
                return "ExternalIoFailure"
            case .InvalidUtf8:
                return "InvalidUtf8"
            case .OrdinaryLoggingRoleUnavailable:
                return "OrdinaryLoggingRoleUnavailable"
            case .PreparedLoggingRoleUnavailable:
                return "PreparedLoggingRoleUnavailable"
            case .TracingRedactorUnavailable:
                return "TracingRedactorUnavailable"
            case .TelemetryContextOwnerLost:
                return "TelemetryContextOwnerLost"
            case .InvalidConsoleChannel:
                return "InvalidConsoleChannel"
            case .HttpReadInterrupted:
                return "HttpReadInterrupted"
            case .HttpReadsClosed:
                return "HttpReadsClosed"
            case .HttpConstructionCancelled:
                return "HttpConstructionCancelled"
            case .NativeChildFailed:
                return "NativeChildFailed"
            case .ChildResultMissing:
                return "ChildResultMissing"
            case .CleanupAllocationRootChanged:
                return "CleanupAllocationRootChanged"
            case .ScopeChildCompletionUnavailable:
                return "ScopeChildCompletionUnavailable"

    @staticmethod
    def from_name(
        name: StringSpan, omitted: UInt = 0, saturated: Bool = False
    ) -> Optional[Self]:
        if name != "CleanupOverflow" and (omitted != 0 or saturated):
            return None
        if name == "MissingEffectRecipe":
            return Self.MissingEffectRecipe
        if name == "PreparedEnvironmentUnpublished":
            return Self.PreparedEnvironmentUnpublished
        if name == "PreparedEnvironmentAliasMismatch":
            return Self.PreparedEnvironmentAliasMismatch
        if name == "PreparedProviderHandoffRefused":
            return Self.PreparedProviderHandoffRefused
        if name == "PreparedConstructionUnbound":
            return Self.PreparedConstructionUnbound
        if name == "MissingInterpreterOutcome":
            return Self.MissingInterpreterOutcome
        if name == "WorkflowConsumed":
            return Self.WorkflowConsumed
        if name == "BindingConsumed":
            return Self.BindingConsumed
        if name == "ResourceScopeEnded":
            return Self.ResourceScopeEnded
        if name == "ResourceReleasedTwice":
            return Self.ResourceReleasedTwice
        if name == "ResourceBodyConsumed":
            return Self.ResourceBodyConsumed
        if name == "ScopeFinalizerConsumed":
            return Self.ScopeFinalizerConsumed
        if name == "ScopeRegistrationClosed":
            return Self.ScopeRegistrationClosed
        if name == "ScopeOutcomeConsumed":
            return Self.ScopeOutcomeConsumed
        if name == "ScopeOwnerDropped":
            return Self.ScopeOwnerDropped
        if name == "ScopeCloseDriverDropped":
            return Self.ScopeCloseDriverDropped
        if name == "RunDriverDropped":
            return Self.RunDriverDropped
        if name == "RunOutcomeConsumed":
            return Self.RunOutcomeConsumed
        if name == "ScheduledTaskDropped":
            return Self.ScheduledTaskDropped
        if name == "TaskSubmissionRejected":
            return Self.TaskSubmissionRejected
        if name == "FiberOutcomeConsumed":
            return Self.FiberOutcomeConsumed
        if name == "FiberOutcomeShared":
            return Self.FiberOutcomeShared
        if name == "FiberObservationOwnership":
            return Self.FiberObservationOwnership
        if name == "ParallelResultMissing":
            return Self.ParallelResultMissing
        if name == "DeferredOutcomeConsumed":
            return Self.DeferredOutcomeConsumed
        if name == "DeferredOutcomeShared":
            return Self.DeferredOutcomeShared
        if name == "QueueOfferConsumed":
            return Self.QueueOfferConsumed
        if name == "ScheduledJobDropped":
            return Self.ScheduledJobDropped
        if name == "JobCallbackConsumed":
            return Self.JobCallbackConsumed
        if name == "JobSubmissionRejected":
            return Self.JobSubmissionRejected
        if name == "CleanupOverflow":
            return Self.cleanup_overflow(omitted, saturated)
        if name == "ClockDeadlineOverflow":
            return Self.ClockDeadlineOverflow
        if name == "ScheduleCountOverflow":
            return Self.ScheduleCountOverflow
        if name == "InvalidSchedulePolicy":
            return Self.InvalidSchedulePolicy
        if name == "StreamCollectionLimitExceeded":
            return Self.StreamCollectionLimitExceeded
        if name == "StreamProducerSlotMissing":
            return Self.StreamProducerSlotMissing
        if name == "StreamBufferValueMissing":
            return Self.StreamBufferValueMissing
        if name == "RequestResolverUnexpectedSuccess":
            return Self.RequestResolverUnexpectedSuccess
        if name == "MissingScheduleRecipe":
            return Self.MissingScheduleRecipe
        if name == "ProviderClosed":
            return Self.ProviderClosed
        if name == "ProviderCapacityFull":
            return Self.ProviderCapacityFull
        if name == "RuntimeStorageRefused":
            return Self.RuntimeStorageRefused
        if name == "ProviderCountOverflow":
            return Self.ProviderCountOverflow
        if name == "ProviderWorkersInsufficient":
            return Self.ProviderWorkersInsufficient
        if name == "NativeCompletionPanicked":
            return Self.NativeCompletionPanicked
        if name == "PoolClosed":
            return Self.PoolClosed
        if name == "PoolCountOverflow":
            return Self.PoolCountOverflow
        if name == "PoolLeaseEnded":
            return Self.PoolLeaseEnded
        if name == "PoolResourceDropped":
            return Self.PoolResourceDropped
        if name == "PoolReleaseDriverDropped":
            return Self.PoolReleaseDriverDropped
        if name == "PoolShutdownDriverDropped":
            return Self.PoolShutdownDriverDropped
        if name == "CacheClosed":
            return Self.CacheClosed
        if name == "CacheShutdownDriverDropped":
            return Self.CacheShutdownDriverDropped
        if name == "WeakCacheLoadConsumed":
            return Self.WeakCacheLoadConsumed
        if name == "WeakCacheKeyDropped":
            return Self.WeakCacheKeyDropped
        if name == "StreamReaderStillOwned":
            return Self.StreamReaderStillOwned
        if name == "InvalidRandomSample":
            return Self.InvalidRandomSample
        if name == "SyncCallbackConsumed":
            return Self.SyncCallbackConsumed
        if name == "TraceCountOverflow":
            return Self.TraceCountOverflow
        if name == "FutureFactoryConsumed":
            return Self.FutureFactoryConsumed
        if name == "ExternalIoFailure":
            return Self.ExternalIoFailure
        if name == "InvalidUtf8":
            return Self.InvalidUtf8
        if name == "OrdinaryLoggingRoleUnavailable":
            return Self.OrdinaryLoggingRoleUnavailable
        if name == "PreparedLoggingRoleUnavailable":
            return Self.PreparedLoggingRoleUnavailable
        if name == "TracingRedactorUnavailable":
            return Self.TracingRedactorUnavailable
        if name == "TelemetryContextOwnerLost":
            return Self.TelemetryContextOwnerLost
        if name == "InvalidConsoleChannel":
            return Self.InvalidConsoleChannel
        if name == "HttpReadInterrupted":
            return Self.HttpReadInterrupted
        if name == "HttpReadsClosed":
            return Self.HttpReadsClosed
        if name == "HttpConstructionCancelled":
            return Self.HttpConstructionCancelled
        if name == "NativeChildFailed":
            return Self.NativeChildFailed
        if name == "ChildResultMissing":
            return Self.ChildResultMissing
        if name == "CleanupAllocationRootChanged":
            return Self.CleanupAllocationRootChanged
        if name == "ScopeChildCompletionUnavailable":
            return Self.ScopeChildCompletionUnavailable
        return None

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.name())
        if self._code == .CleanupOverflow:
            writer.write(
                "(omitted=", self.omitted, ", saturated=", self.saturated, ")"
            )


enum DefectKindTag(
    Copyable,
    Equatable,
    ImplicitlyCopyable,
    Movable,
    UnsafeAuditedCapture,
    Writable,
):
    case Custom
    case CallbackPanic
    case Library

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass


@fieldwise_init
struct DefectKind(Equatable, ImplicitlyCopyable, Movable, Writable):
    var tag: DefectKindTag
    var reason: Optional[LibraryDefect]
    comptime Custom = Self(DefectKindTag.Custom, None)
    comptime CallbackPanic = Self(DefectKindTag.CallbackPanic, None)

    @staticmethod
    def Library(reason: LibraryDefect) -> Self:
        return Self(DefectKindTag.Library, reason)

    def __eq__(self, other: Self) -> Bool:
        return self.tag == other.tag and self.reason == other.reason

    def __ne__(self, other: Self) -> Bool:
        return not self == other

    def write_to(self, mut writer: Some[Writer]):
        match self.tag:
            case .Custom:
                writer.write("Custom")
            case .CallbackPanic:
                writer.write("CallbackPanic")
            case .Library:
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
            var output = Pointer[UInt8, MutUnsafeUntrackedOrigin](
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
            var pointer = Pointer[UInt8, MutUnsafeUntrackedOrigin](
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


enum PanicMessageOverflow(
    Copyable,
    Equatable,
    ImplicitlyCopyable,
    Movable,
    UnsafeAuditedCapture,
    Writable,
):
    case Summary
    case Utf8Prefix

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass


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
        if config.slots < 0 or config.bytes_per_message < 0:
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
        var summary = truncated and self._overflow == PanicMessageOverflow.Summary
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
