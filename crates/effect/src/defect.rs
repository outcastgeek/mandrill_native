//! Typed diagnostics for failures outside the domain-error channel.

use crate::internal::destruction::MetadataLock;
use crate::memory::{
    Bytes, FixedVector, MemoryError, PreparedMemory, RegionId, SharedSlot, SlotLease, SlotPool,
    Text,
};
use std::alloc::Layout;
use std::any::Any;
use std::sync::Arc;
#[cfg(test)]
mod static_tests;
mod utf8;
pub use utf8::{PreparedUtf8DiagnosticPool, PreparedUtf8DiagnosticReservation};

/// Stable identities for infrastructure failures raised by the Effect implementation.
///
/// These conditions occupy the defect channel. Diagnostic wording is for
/// people; use this identity when inspecting or recording a library failure.
/// Serialized variant names are part of the stored-outcome version 1 protocol;
/// renaming one requires a deliberate format migration.
#[derive(Clone, Copy, Debug, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub enum LibraryDefect {
    /// The required effect recipe is missing.
    MissingEffectRecipe,
    /// Prepared subtree execution preceded its owned environment publication.
    PreparedEnvironmentUnpublished,
    /// Two prepared views claimed the same backing with incompatible types.
    PreparedEnvironmentAliasMismatch,
    /// Accepted physical provider preparation lost its guaranteed queue handoff.
    PreparedProviderHandoffRefused,
    /// A validated affine construction value was missing at execution.
    PreparedConstructionUnbound,
    /// The required interpreter outcome is missing.
    MissingInterpreterOutcome,
    /// The workflow was already consumed by a previous execution.
    WorkflowConsumed,
    /// The binding was already consumed by a previous execution.
    BindingConsumed,
    /// The resource was used after its owning scope closed.
    ResourceScopeEnded,
    /// A release callback attempted to settle the resource twice.
    ResourceReleasedTwice,
    /// The resource body was already consumed by a previous execution.
    ResourceBodyConsumed,
    /// The scope finalizer was already consumed by a previous execution.
    ScopeFinalizerConsumed,
    /// The scope registration has closed admission for new work.
    ScopeRegistrationClosed,
    /// The scope outcome was already consumed by a previous execution.
    ScopeOutcomeConsumed,
    /// The scope owner owner was dropped before settlement.
    ScopeOwnerDropped,
    /// The scope close driver owner was dropped before settlement.
    ScopeCloseDriverDropped,
    /// The run driver owner was dropped before settlement.
    RunDriverDropped,
    /// The run outcome was already consumed by a previous execution.
    RunOutcomeConsumed,
    /// The scheduled task owner was dropped before settlement.
    ScheduledTaskDropped,
    /// The task submission was rejected before ownership transfer.
    TaskSubmissionRejected,
    /// The fiber outcome was already consumed by a previous execution.
    FiberOutcomeConsumed,
    /// The fiber outcome still has shared observers, so owned transfer is unavailable.
    FiberOutcomeShared,
    /// The fiber outcome cannot be moved while another observer owns it.
    FiberObservationOwnership,
    /// The required parallel result was absent.
    ParallelResultMissing,
    /// The deferred outcome was already consumed by a previous execution.
    DeferredOutcomeConsumed,
    /// The deferred outcome still has shared observers, so owned transfer is unavailable.
    DeferredOutcomeShared,
    /// The queue offer was already consumed by a previous execution.
    QueueOfferConsumed,
    /// The scheduled job owner was dropped before settlement.
    ScheduledJobDropped,
    /// The job callback was already consumed by a previous execution.
    JobCallbackConsumed,
    /// The job submission was rejected before ownership transfer.
    JobSubmissionRejected,
    /// Secondary cleanup entries exceeded their reserved capacity.
    CleanupOverflow {
        /// Number of secondary cleanup entries omitted from retained diagnostics.
        omitted: usize,
        /// Whether the omitted-entry count reached its representable maximum.
        saturated: bool,
    },
    /// Computing clock deadline exceeded its supported range.
    ClockDeadlineOverflow,
    /// Computing schedule count exceeded its supported range.
    ScheduleCountOverflow,
    /// The schedule policy failed validation.
    InvalidSchedulePolicy,
    /// Collecting the stream exceeded the caller’s bound.
    StreamCollectionLimitExceeded,
    /// The required schedule recipe is missing.
    MissingScheduleRecipe,
    /// The provider has closed admission for new work.
    ProviderClosed,
    /// The provider’s admission bound rejected new work.
    ProviderCapacityFull,
    /// An explicitly frame-backed interpreter refused storage without an application mapper.
    RuntimeStorageRefused,
    /// Computing provider count exceeded its supported range.
    ProviderCountOverflow,
    /// The provider cannot drive child work independently.
    ProviderWorkersInsufficient,
    /// A native completion callback unwound while settling work.
    NativeCompletionPanicked,
    /// The pool has closed admission for new work.
    PoolClosed,
    /// The requested pool population target exceeds the configured capacity bound.
    PoolCapacityExceeded,
    /// Computing pool count exceeded its supported range.
    PoolCountOverflow,
    /// The leased pool resource is no longer valid.
    PoolLeaseEnded,
    /// The pool resource owner was dropped before settlement.
    PoolResourceDropped,
    /// The pool release driver owner was dropped before settlement.
    PoolReleaseDriverDropped,
    /// The pool shutdown driver owner was dropped before settlement.
    PoolShutdownDriverDropped,
    /// The cache has closed admission for new work.
    CacheClosed,
    /// The cache shutdown driver owner was dropped before settlement.
    CacheShutdownDriverDropped,
    /// The weak cache load was already consumed by a previous execution.
    WeakCacheLoadConsumed,
    /// The weak cache key owner was dropped before settlement.
    WeakCacheKeyDropped,
    /// A stream reader remains live at the close boundary.
    StreamReaderStillOwned,
    /// The required stream producer slot was absent.
    StreamProducerSlotMissing,
    /// The required stream buffer value was absent.
    StreamBufferValueMissing,
    /// A resolver returned success where failure was required.
    RequestResolverUnexpectedSuccess,
    /// The random sample failed validation.
    InvalidRandomSample,
    /// The sync callback was already consumed by a previous execution.
    SyncCallbackConsumed,
    /// Computing trace count exceeded its supported range.
    TraceCountOverflow,
    /// The future factory was already consumed by a previous execution.
    FutureFactoryConsumed,
    /// An external I/O provider failed.
    ExternalIoFailure,
    /// The utf8 failed validation.
    InvalidUtf8,
}

impl LibraryDefect {
    // Each string presents the corresponding typed condition. No interpreter,
    // recovery, ownership, or provider decision uses this diagnostic text.
    ///
    /// # Returns
    /// Type: `&'static str`.
    const fn message(self) -> &'static str {
        match self {
            Self::MissingEffectRecipe => "Missing Effect recipe",
            Self::PreparedEnvironmentUnpublished => "Prepared environment has not been published",
            Self::PreparedEnvironmentAliasMismatch => "Prepared environment alias type mismatch",
            Self::PreparedProviderHandoffRefused => "Prepared provider handoff invariant violated",
            Self::PreparedConstructionUnbound => "Prepared construction invariant violated",
            Self::MissingInterpreterOutcome => "Interpreter completed without an outcome",
            Self::WorkflowConsumed => "Workflow was consumed",
            Self::BindingConsumed => "Binding was consumed",
            Self::ResourceScopeEnded => "Resource scope has ended",
            Self::ResourceReleasedTwice => "Resource released twice",
            Self::ResourceBodyConsumed => "Resource body was consumed",
            Self::ScopeFinalizerConsumed => "Scope finalizer consumed",
            Self::ScopeRegistrationClosed => "Cannot register in a closing or closed scope",
            Self::ScopeOutcomeConsumed => "Scope cleanup outcome already consumed",
            Self::ScopeOwnerDropped => "Scope owner dropped before closing",
            Self::ScopeCloseDriverDropped => "Scope close driver dropped before settlement",
            Self::RunDriverDropped => "Owned run driver dropped before settlement",
            Self::RunOutcomeConsumed => "Owned run outcome already consumed",
            Self::ScheduledTaskDropped => "Scheduled task dropped before settlement",
            Self::TaskSubmissionRejected => "Task submission rejected by its provider",
            Self::FiberOutcomeConsumed => "Fiber outcome already consumed by an observer or scope",
            Self::FiberOutcomeShared => "Fiber outcome still has shared owners",
            Self::FiberObservationOwnership => "Fiber observation ownership transition was invalid",
            Self::ParallelResultMissing => "Parallel result slot was missing or already filled",
            Self::DeferredOutcomeConsumed => "Deferred outcome already consumed by an observer",
            Self::DeferredOutcomeShared => "Deferred outcome still has shared owners",
            Self::QueueOfferConsumed => "Owned queue offer candidate already consumed",
            Self::ScheduledJobDropped => "Scheduled worker job dropped before settlement",
            Self::JobCallbackConsumed => "Owned worker callback already consumed",
            Self::JobSubmissionRejected => "Worker job submission rejected by its provider",
            Self::CleanupOverflow { .. } => "Cleanup failures exceeded reserved capacity",
            Self::ClockDeadlineOverflow => "Clock deadline exceeds its representable time range",
            Self::ScheduleCountOverflow => "Schedule recurrence count overflowed",
            Self::InvalidSchedulePolicy => "Schedule policy is invalid",
            Self::StreamCollectionLimitExceeded => "Stream exceeded the caller's collection limit",
            Self::StreamProducerSlotMissing => {
                "Stream producer slot was missing during observation"
            }
            Self::StreamBufferValueMissing => "Stream buffer value was missing during admission",
            Self::RequestResolverUnexpectedSuccess => {
                "Failure-only request conversion received success"
            }
            Self::MissingScheduleRecipe => "Schedule recipe was missing",
            Self::ProviderClosed => "Provider admission is closed",
            Self::ProviderCapacityFull => "Provider admission capacity is full",
            Self::RuntimeStorageRefused => "The selected run storage refused interpreter admission",
            Self::ProviderCountOverflow => "Provider operation count overflowed",
            Self::ProviderWorkersInsufficient => "Provider has insufficient independent workers",
            Self::NativeCompletionPanicked => "Native completion callback panicked",
            Self::PoolClosed => "Pool is closed",
            Self::PoolCapacityExceeded => "Pool target exceeds configured capacity bound",
            Self::PoolCountOverflow => "Pool resource count overflowed",
            Self::PoolLeaseEnded => "Pool lease has ended",
            Self::PoolResourceDropped => "Pool resource dropped without awaited disposal",
            Self::PoolReleaseDriverDropped => "Pool release driver dropped before settlement",
            Self::PoolShutdownDriverDropped => "Pool shutdown driver dropped before settlement",
            Self::CacheClosed => "Cache is closed",
            Self::CacheShutdownDriverDropped => "Cache shutdown driver dropped before settlement",
            Self::WeakCacheLoadConsumed => "Weak cache miss loader already consumed",
            Self::WeakCacheKeyDropped => "Weak cache key no longer has an owner",
            Self::StreamReaderStillOwned => "Async stream reader is still owned during release",
            Self::InvalidRandomSample => "Random sample is outside the unit interval",
            Self::SyncCallbackConsumed => "Owned synchronous callback already consumed",
            Self::TraceCountOverflow => "Tracer span count overflowed",
            Self::FutureFactoryConsumed => "Owned future factory already consumed",
            Self::ExternalIoFailure => "An external I/O operation failed",
            Self::InvalidUtf8 => "Input is not valid UTF-8",
        }
    }
}

/// Classification independent of a defect's human-readable diagnostic.
#[derive(Clone, Copy, Debug, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub enum DefectKind {
    /// Explicit diagnostic supplied by application or adapter code.
    Custom,
    /// A caught unwind, including a panic with no string payload.
    CallbackPanic,
    /// A specific library invariant or execution-ownership failure.
    Library(LibraryDefect),
}

#[derive(Clone)]
/// Variants of cause used by defect.
enum Cause {
    Custom(Arc<str>),
    StaticCustom(&'static str),
    CallbackPanic(Option<Arc<str>>),
    PreparedPanic(DiagnosticCell),
    PreparedUtf8(DiagnosticCell<utf8::Utf8DiagnosticData>),
    Library(LibraryDefect),
    Memory(MemoryError),
    LibraryDetail(LibraryDefect, Arc<str>),
}

impl PartialEq for Cause {
    fn eq(&self, other: &Self) -> bool {
        match (self, other) {
            (Self::Custom(a), Self::Custom(b)) => a == b,
            (Self::StaticCustom(a), Self::StaticCustom(b)) => a == b,
            (Self::StaticCustom(a), Self::Custom(b)) | (Self::Custom(b), Self::StaticCustom(a)) => {
                *a == b.as_ref()
            }
            (Self::CallbackPanic(a), Self::CallbackPanic(b)) => a == b,
            (Self::PreparedPanic(a), Self::PreparedPanic(b)) => {
                a.message() == b.message() && a.metadata() == b.metadata()
            }
            (Self::CallbackPanic(Some(a)), Self::PreparedPanic(b))
            | (Self::PreparedPanic(b), Self::CallbackPanic(Some(a))) => {
                !b.metadata().truncated && a.as_ref() == b.message()
            }
            (Self::PreparedUtf8(a), Self::PreparedUtf8(b)) => {
                a.utf8_message() == b.utf8_message() && a.utf8_error() == b.utf8_error()
            }
            (Self::PreparedUtf8(a), Self::LibraryDetail(LibraryDefect::InvalidUtf8, b))
            | (Self::LibraryDetail(LibraryDefect::InvalidUtf8, b), Self::PreparedUtf8(a)) => {
                a.utf8_message() == b.as_ref()
            }
            (Self::Library(a), Self::Library(b)) => a == b,
            (Self::Memory(a), Self::Memory(b)) => a == b,
            (Self::LibraryDetail(a, x), Self::LibraryDetail(b, y)) => a == b && x == y,
            _ => false,
        }
    }
}
impl Eq for Cause {}

/// An unexpected failure with a typed identity and a presentation diagnostic.
///
/// Equality includes the identity. A custom diagnostic cannot impersonate a
/// library failure or a panic by using the same message.
#[derive(Clone, PartialEq, Eq)]
pub struct Defect {
    cause: Cause,
}

// Consume secondary cleanup payloads after the original failure is recorded.
// Each finite payload chain is retired through separate unwinds; an arbitrary
// infinite chain of panicking destructors cannot be forced to terminate.
/// Destroy a secondary panic payload, retiring any further payload raised by its destructor.
pub fn retire_panic_payload(mut payload: Box<dyn Any + Send>) {
    while let Err(next) = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| drop(payload))) {
        payload = next;
    }
}

// Sequential cleanup preserves the first ordinary panic while ensuring every
// independent owner is attempted. During an existing unwind all are secondary.
/// Attempt independent cleanup actions while preserving the first propagating panic.
pub struct CleanupUnwinds {
    /// First cleanup panic to resume after all actions have been attempted.
    first: Option<Box<dyn Any + Send>>,
    /// Whether cleanup began outside an existing unwind.
    propagate: bool,
}
impl CleanupUnwinds {
    /// Begin cleanup, suppressing secondary panics when already unwinding.
    #[must_use]
    pub fn new() -> Self {
        Self {
            first: None,
            propagate: !std::thread::panicking(),
        }
    }
    /// Attempt one cleanup action and retain or retire its panic payload.
    pub fn capture(&mut self, cleanup: impl FnOnce()) {
        if let Err(payload) = std::panic::catch_unwind(std::panic::AssertUnwindSafe(cleanup)) {
            if self.propagate && self.first.is_none() {
                self.first = Some(payload);
            } else {
                retire_panic_payload(payload);
            }
        }
    }
    /// Resume the first retained panic after all cleanup actions have run.
    pub fn finish(self) {
        if let Some(payload) = self.first {
            std::panic::resume_unwind(payload);
        }
    }
}

impl Default for CleanupUnwinds {
    fn default() -> Self {
        Self::new()
    }
}

// Readiness and the operation's outcome are published before waking an
// external observer. Its scheduling callback cannot change that settled result
// or prevent delivery to other observers. A panicking observer is not promised
// to schedule itself; its owned panic payload still receives complete cleanup.
/// Wake a settled observer while retiring any panic from its scheduling callback.
pub fn wake_observer(waker: &futures_util::task::AtomicWaker) {
    if let Err(payload) = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| waker.wake())) {
        retire_panic_payload(payload);
    }
}

// A normal observer destructor keeps its original propagation behavior. During
// an existing unwind it is secondary cleanup and must not replace that failure.
/// Drop an observer waker, suppressing its panic only during an existing unwind.
pub fn drop_observer_waker(waker: Option<std::task::Waker>) {
    if !std::thread::panicking() {
        drop(waker);
    } else if let Err(payload) =
        std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| drop(waker)))
    {
        retire_panic_payload(payload);
    }
}

impl Defect {
    /// Retain the exact diagnostic without allocating; refusal leaves this owner unchanged.
    /// # Errors
    /// Returns actual prepared diagnostic ownership admission refusal; the original owner remains unchanged.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        let cause = match &self.cause {
            Cause::Custom(message) => Cause::Custom(Arc::clone(message)),
            Cause::StaticCustom(message) => Cause::StaticCustom(message),
            Cause::CallbackPanic(message) => Cause::CallbackPanic(message.as_ref().map(Arc::clone)),
            Cause::PreparedPanic(cell) => Cause::PreparedPanic(DiagnosticCell(cell.0.try_clone()?)),
            Cause::PreparedUtf8(cell) => Cause::PreparedUtf8(DiagnosticCell(cell.0.try_clone()?)),
            Cause::Library(reason) => Cause::Library(*reason),
            Cause::Memory(error) => Cause::Memory(*error),
            Cause::LibraryDetail(reason, message) => {
                Cause::LibraryDetail(*reason, Arc::clone(message))
            }
        };
        Ok(Self { cause })
    }

    /// Construct a typed library condition, including in a const context.
    #[must_use]
    /// # Parameters
    /// - `reason` (`LibraryDefect`): The reason supplied to this operation.
    ///
    /// # Returns
    /// Type: `Self`.
    pub const fn library(reason: LibraryDefect) -> Self {
        Self {
            cause: Cause::Library(reason),
        }
    }

    /// Construct an application- or adapter-supplied diagnostic.
    #[must_use]
    /// # Parameters
    /// - `message` (`impl Into<Arc<str>>`): Text or payload transferred to the selected consumer.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn new(message: impl Into<Arc<str>>) -> Self {
        Self {
            cause: Cause::Custom(message.into()),
        }
    }

    /// Retain an adapter's static custom diagnostic without allocating an owner.
    /// Its identity and equality match the same message passed to `new`.
    #[must_use]
    pub const fn static_message(message: &'static str) -> Self {
        Self {
            cause: Cause::StaticCustom(message),
        }
    }

    #[must_use]
    /// Classify an I/O failure as a defect while retaining its diagnostic message.
    ///
    /// # Parameters
    /// - `error` (`std::io::Error`): The error to propagate or record.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn from_io(error: impl std::borrow::Borrow<std::io::Error>) -> Self {
        let error: &std::io::Error = std::borrow::Borrow::borrow(&error);
        Self {
            cause: Cause::LibraryDetail(
                LibraryDefect::ExternalIoFailure,
                Arc::from(error.to_string()),
            ),
        }
    }
    #[must_use]
    /// Classify a UTF-8 conversion failure as a defect.
    ///
    /// # Parameters
    /// - `error` (`std::string::FromUtf8Error`): The error to propagate or record.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn from_utf8(error: impl std::borrow::Borrow<std::string::FromUtf8Error>) -> Self {
        let error: &std::string::FromUtf8Error = std::borrow::Borrow::borrow(&error);
        Self {
            cause: Cause::LibraryDetail(LibraryDefect::InvalidUtf8, Arc::from(error.to_string())),
        }
    }

    #[must_use]
    /// # Returns
    /// Type: `DefectKind`.
    pub const fn kind(&self) -> DefectKind {
        match &self.cause {
            Cause::Custom(_) | Cause::StaticCustom(_) => DefectKind::Custom,
            Cause::CallbackPanic(_) | Cause::PreparedPanic(_) => DefectKind::CallbackPanic,
            Cause::PreparedUtf8(_) => DefectKind::Library(LibraryDefect::InvalidUtf8),
            Cause::Memory(_) => DefectKind::Library(LibraryDefect::RuntimeStorageRefused),
            Cause::Library(reason) | Cause::LibraryDetail(reason, _) => {
                DefectKind::Library(*reason)
            }
        }
    }

    /// Human-readable presentation only; inspect `kind()` for semantic identity.
    #[must_use]
    /// # Returns
    /// Type: `&str`.
    pub fn message(&self) -> &str {
        match &self.cause {
            Cause::StaticCustom(message) => message,
            Cause::Custom(message)
            | Cause::CallbackPanic(Some(message))
            | Cause::LibraryDetail(_, message) => message,
            Cause::CallbackPanic(None) => "User callback panicked with a non-string payload",
            Cause::PreparedPanic(cell) => cell.message(),
            Cause::PreparedUtf8(cell) => cell.utf8_message(),
            Cause::Library(reason) => reason.message(),
            Cause::Memory(_) => "The selected memory refused ownership capture",
        }
    }

    /// Exact typed refusal retained inline, without a heap diagnostic owner.
    #[must_use]
    pub const fn memory_error(&self) -> Option<MemoryError> {
        match &self.cause {
            Cause::Memory(error) => Some(*error),
            Cause::Custom(_)
            | Cause::StaticCustom(_)
            | Cause::CallbackPanic(_)
            | Cause::PreparedPanic(_)
            | Cause::PreparedUtf8(_)
            | Cause::Library(_)
            | Cause::LibraryDetail(..) => None,
        }
    }

    /// Structured standard UTF-8 offsets retained by a prepared diagnostic.
    #[must_use]
    pub fn utf8_error(&self) -> Option<std::str::Utf8Error> {
        match &self.cause {
            Cause::PreparedUtf8(cell) => cell.utf8_error(),
            Cause::Custom(_)
            | Cause::StaticCustom(_)
            | Cause::CallbackPanic(_)
            | Cause::PreparedPanic(_)
            | Cause::Library(_)
            | Cause::Memory(_)
            | Cause::LibraryDetail(..) => None,
        }
    }
    /// Whether a caller-selected prepared overflow policy lost message bytes.
    #[must_use]
    pub fn panic_message_truncated(&self) -> bool {
        match &self.cause {
            Cause::PreparedPanic(cell) => cell.metadata().truncated,
            Cause::PreparedUtf8(_)
            | Cause::Custom(_)
            | Cause::StaticCustom(_)
            | Cause::CallbackPanic(_)
            | Cause::Library(_)
            | Cause::Memory(_)
            | Cause::LibraryDetail(_, _) => false,
        }
    }
    /// Original string payload size, when the panic payload contained a string.
    #[must_use]
    pub fn panic_original_length(&self) -> Option<usize> {
        match &self.cause {
            Cause::CallbackPanic(Some(message)) => Some(message.len()),
            Cause::PreparedPanic(cell) => Some(cell.metadata().original_length),
            Cause::PreparedUtf8(_)
            | Cause::Custom(_)
            | Cause::StaticCustom(_)
            | Cause::CallbackPanic(None)
            | Cause::Library(_)
            | Cause::Memory(_)
            | Cause::LibraryDetail(_, _) => None,
        }
    }

    /// Translate a caught unwind into the panic defect channel.
    ///
    /// The payload is inspected only for a diagnostic. It never transports an
    /// Effect success or expected error, and does not select library behavior.
    #[must_use]
    /// # Parameters
    /// - `payload` (`Box<dyn Any + Send>`): Application data moved into the message or stored record.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn from_panic(payload: Box<dyn Any + Send>) -> Self {
        let message = payload.downcast_ref::<String>().map_or_else(
            || {
                payload
                    .downcast_ref::<&str>()
                    .map(|message| Arc::<str>::from(*message))
            },
            |message| Some(Arc::<str>::from(message.as_str())),
        );
        let defect = Self {
            cause: Cause::CallbackPanic(message),
        };
        retire_panic_payload(payload);
        defect
    }
}

impl From<MemoryError> for Defect {
    fn from(error: MemoryError) -> Self {
        Self {
            cause: Cause::Memory(error),
        }
    }
}

impl From<LibraryDefect> for Defect {
    ///
    /// # Parameters
    /// - `reason` (`LibraryDefect`): The reason supplied to this operation.
    ///
    /// # Returns
    /// Type: `Self`.
    fn from(reason: LibraryDefect) -> Self {
        Self::library(reason)
    }
}

impl std::fmt::Debug for Defect {
    ///
    /// # Parameters
    /// - `f` (`&mut std::fmt::Formatter<'_>`): The f supplied to this operation.
    ///
    /// # Returns
    /// Type: `std::fmt::Result`.
    /// Returns `std::fmt::Result`.
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        let mut diagnostic = f.debug_struct(stringify!(Defect));
        diagnostic
            .field(stringify!(kind), &self.kind())
            .field(stringify!(message), &self.message());
        if let Some(error) = self.memory_error() {
            diagnostic.field("memory", &error);
        }
        diagnostic.finish()
    }
}

/// Explicit caller-selected treatment for a panic message exceeding its buffer.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum PanicMessageOverflow {
    /// Use a static summary and record the original byte length.
    Summary,
    /// Retain the largest valid UTF-8 prefix fitting the selected buffer.
    Utf8Prefix,
}
/// No capacity or overflow policy is selected implicitly.
#[derive(Clone, Copy, Debug)]
pub struct PreparedPanicConfig {
    /// Maximum simultaneously retained prepared panic diagnostics.
    pub slots: usize,
    /// Physical UTF-8 storage available to each panic message.
    pub bytes_per_message: Bytes,
    /// Caller-selected behavior when a message exceeds its byte buffer.
    pub overflow: PanicMessageOverflow,
}
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
struct DiagnosticMetadata {
    truncated: bool,
    original_length: usize,
    summary: bool,
}
struct DiagnosticData {
    text: Text<'static>,
    metadata: DiagnosticMetadata,
}

// This shared slot has no writer or registry owner. Every retained Defect
// keeps its own counted view; only the last release permits a new writer.
struct DiagnosticCell<T: 'static = DiagnosticData>(SharedSlot<'static, T>);
impl<T: 'static> Clone for DiagnosticCell<T> {
    #[expect(
        clippy::panic,
        reason = "Clone cannot return owner-limit refusal; retain its typed MemoryError panic payload"
    )]
    fn clone(&self) -> Self {
        match self.0.try_clone() {
            Ok(cell) => Self(cell),
            // Clone cannot return the owner-limit failure. Do not lose the
            // diagnostic, create a heap copy, or return an uncounted alias.
            Err(error) => std::panic::panic_any(error),
        }
    }
}

impl DiagnosticCell<DiagnosticData> {
    fn metadata(&self) -> DiagnosticMetadata {
        self.0.metadata
    }
    fn message(&self) -> &str {
        if self.0.metadata.summary {
            "Panic message exceeded prepared diagnostic capacity"
        } else {
            self.0.text.as_str()
        }
    }
}
type DiagnosticSlot = SlotPool<'static, DiagnosticData>;

struct PanicRegistry {
    // Each pool owns exactly one cell, so retaining a defect after registry
    // destruction does not pin the other cells or their text allocations.
    cells: FixedVector<'static, DiagnosticSlot>,
    overflow: PanicMessageOverflow,
}
/// Region-backed panic diagnostic cells and their admission registry.
pub struct PreparedPanicPool {
    registry: SharedSlot<'static, MetadataLock<PanicRegistry>>,
}
/// An exclusive pre-admitted writer; it cannot be cloned.
pub struct PreparedPanicReservation {
    cell: SlotLease<'static, DiagnosticData>,
    overflow: PanicMessageOverflow,
}
/// Prepared layout accounting, before allocator headers and padding.
#[derive(Clone, Copy, Debug)]
pub struct PreparedPanicDemand {
    /// Registry, cell handles, individual cell pools, and text payloads.
    pub region_payload: Bytes,
    /// Zero: the prepared pool no longer creates System controls.
    pub startup_system_controls: usize,
    /// Zero: no System control layout is requested by the prepared pool.
    pub startup_system_requested_layout_estimate: Bytes,
}
impl PreparedPanicPool {
    /// Calculate the checked selected-region payload for all prepared storage.
    /// # Errors
    /// Returns layout or arithmetic overflow errors for unrepresentable registry, slot or message capacities.
    pub fn demand(config: PreparedPanicConfig) -> Result<PreparedPanicDemand, MemoryError> {
        let handles = Layout::array::<DiagnosticSlot>(config.slots)
            .map_err(|_| MemoryError::InvalidLayout)?;
        let text_payload = if config.slots == 0 {
            Bytes::new(0)
        } else {
            let layout = Layout::array::<u8>(config.bytes_per_message.get())
                .map_err(|_| MemoryError::InvalidLayout)?;
            Bytes::new(layout.size()).checked_mul(config.slots)?
        };
        let region_payload = SlotPool::<MetadataLock<PanicRegistry>>::storage_bytes(1)?
            .checked_add(Bytes::new(handles.size()))?
            .checked_add(DiagnosticSlot::storage_bytes(1)?.checked_mul(config.slots)?)?
            .checked_add(text_payload)?;
        Ok(PreparedPanicDemand {
            region_payload,
            startup_system_controls: 0,
            startup_system_requested_layout_estimate: Bytes::new(0),
        })
    }
    /// Prepare the registry, independently retained cells and all text buffers
    /// from the caller's selected region. Partial startup drops already-built cells.
    /// # Errors
    /// Returns invalid demand or actual selected-region registry, diagnostic-slot or text-storage preparation errors.
    pub fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        config: PreparedPanicConfig,
    ) -> Result<Self, MemoryError> {
        let _ = Self::demand(config)?;
        let mut cells = FixedVector::prepare(memory.allocator(region)?, config.slots)?;
        for _ in 0..config.slots {
            cells.push_reserved(memory.slots(region, 1, |_| {
                Ok(DiagnosticData {
                    text: memory.text(region, config.bytes_per_message)?,
                    metadata: DiagnosticMetadata {
                        truncated: false,
                        original_length: 0,
                        summary: false,
                    },
                })
            })?);
        }
        let mut registry = Some(PanicRegistry {
            cells,
            overflow: config.overflow,
        });
        let pool = memory.slots(region, 1, |_| {
            Ok(MetadataLock::new(
                registry.take().ok_or(MemoryError::NoSlot)?,
            ))
        })?;
        Ok(Self {
            registry: pool.checkout()?.share(),
        })
    }
    /// Number of physically prepared diagnostic slots.
    #[must_use]
    pub fn capacity(&self) -> usize {
        self.registry.lock().cells.capacity()
    }
    /// Fallibly retain this prepared registry without allocating a new control.
    /// # Errors
    /// Returns actual prepared diagnostic ownership admission refusal; the original owner remains unchanged.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            registry: self.registry.try_clone()?,
        })
    }
    /// Claim a concrete slot before a callback that can panic is invoked.
    /// # Errors
    /// Returns actual diagnostic slot or ownership admission refusal when no slot can be claimed.
    pub fn try_reserve(&self) -> Result<PreparedPanicReservation, MemoryError> {
        let registry = self.registry.lock();
        let cell = checkout_diagnostic(
            &mut registry.cells.as_slice().iter(),
            DiagnosticSlot::checkout,
        )?;
        Ok(PreparedPanicReservation {
            cell,
            overflow: registry.overflow,
        })
    }

    /// Claim a fixed group of actual slots without blocking on admission gates.
    /// On success every entry is `Some`; a short group is retired after the
    /// registry gate is released. Busy cells can be skipped, but a shortage
    /// after encountering one reports `MemoryError::Busy` rather than `NoSlot`.
    /// Returning a partial group still synchronizes with each slot's owners.
    /// # Errors
    /// Returns registry contention, actual slot/ownership refusal, or `Busy`/`NoSlot` if the complete group cannot be admitted; partial reservations are retired.
    pub fn try_reserve_group<const N: usize>(
        &self,
    ) -> Result<[Option<PreparedPanicReservation>; N], MemoryError> {
        let mut reservations = std::array::from_fn(|_| None);
        let Some(registry) = self.registry.try_lock() else {
            return Err(MemoryError::Busy);
        };
        let overflow = registry.overflow;
        let mut cells = registry.cells.as_slice().iter();
        let mut busy = false;
        let result = reservations.iter_mut().try_for_each(|target| {
            let cell = checkout_diagnostic(&mut cells, |cell| match cell.try_checkout() {
                Err(MemoryError::Busy) => {
                    busy = true;
                    Err(MemoryError::NoSlot)
                }
                result => result,
            })?;
            *target = Some(PreparedPanicReservation { cell, overflow });
            Ok(())
        });
        drop(registry);
        match result {
            Ok(()) => Ok(reservations),
            Err(MemoryError::NoSlot) if busy => Err(MemoryError::Busy),
            Err(error) => Err(error),
        }
    }
}

fn checkout_diagnostic<'a, T: 'static>(
    cells: &mut impl Iterator<Item = &'a SlotPool<'static, T>>,
    mut checkout: impl FnMut(&SlotPool<'static, T>) -> Result<SlotLease<'static, T>, MemoryError>,
) -> Result<SlotLease<'static, T>, MemoryError> {
    for cell in cells {
        match checkout(cell) {
            Err(MemoryError::NoSlot) => {}
            result => return result,
        }
    }
    Err(MemoryError::NoSlot)
}
impl PreparedPanicReservation {
    /// Freeze a caught panic into this admitted slot. The runtime's panic Box is
    /// externally allocated and is not charged as prepared diagnostic backing.
    #[must_use]
    pub fn capture(self, payload: Box<dyn Any + Send>) -> Defect {
        let defect = self.capture_borrowed(payload.as_ref());
        retire_panic_payload(payload);
        defect
    }
    /// Capture supported panic text without moving the provider-owned payload.
    /// The caller retains the original payload and its working-set owner.
    #[must_use]
    pub fn capture_borrowed(mut self, payload: &(dyn Any + Send)) -> Defect {
        let message = payload
            .downcast_ref::<String>()
            .map(String::as_str)
            .or_else(|| payload.downcast_ref::<&str>().copied());
        let Some(message) = message else {
            return Defect {
                cause: Cause::CallbackPanic(None),
            };
        };
        let data = &mut *self.cell;
        data.text.clear();
        let capacity = data.text.capacity().get();
        let truncated = message.len() > capacity;
        let summary = truncated && self.overflow == PanicMessageOverflow::Summary;
        let mut end = message.len().min(capacity);
        while !message.is_char_boundary(end) {
            end -= 1;
        }
        if !summary {
            // SAFETY: end is within the message and is a UTF-8 boundary.
            let prefix = unsafe { message.get_unchecked(..end) };
            // SAFETY: the prefix length is bounded by this Text's capacity.
            unsafe { data.text.replace_prevalidated(prefix) };
        }
        data.metadata = DiagnosticMetadata {
            truncated,
            original_length: message.len(),
            summary,
        };
        Defect {
            cause: Cause::PreparedPanic(DiagnosticCell(self.cell.share())),
        }
    }
}

#[cfg(test)]
mod panic_payload_tests {
    use super::*;
    use crate::memory::{MemoryPlan, Partition};
    use std::sync::atomic::{AtomicUsize, Ordering};

    struct PanickingPayload {
        drops: Arc<AtomicUsize>,
        nested: bool,
    }
    impl Drop for PanickingPayload {
        fn drop(&mut self) {
            self.drops.fetch_add(1, Ordering::SeqCst);
            if self.nested {
                std::panic::resume_unwind(Box::new(Self {
                    drops: Arc::clone(&self.drops),
                    nested: false,
                }));
            }
            std::panic::resume_unwind(Box::new("secondary panic payload destructor"));
        }
    }

    #[test]
    fn ordinary_and_prepared_panic_capture_retire_panicking_payloads() -> Result<(), MemoryError> {
        let region = RegionId(0);
        let bytes = Bytes::new(64 * 1024);
        let partitions = [Partition {
            id: region,
            capacity: bytes,
        }];
        let memory = MemoryPlan::new(bytes, &partitions)?
            .metadata(region)?
            .prepare()?;
        let pool = PreparedPanicPool::prepare(
            &memory,
            region,
            PreparedPanicConfig {
                slots: 1,
                bytes_per_message: Bytes::new(64),
                overflow: PanicMessageOverflow::Utf8Prefix,
            },
        )?;
        let drops = Arc::new(AtomicUsize::new(0));
        let ordinary = Defect::from_panic(Box::new(PanickingPayload {
            drops: Arc::clone(&drops),
            nested: true,
        }));
        assert_eq!(drops.load(Ordering::SeqCst), 2);
        assert_eq!(ordinary.kind(), DefectKind::CallbackPanic);
        assert_eq!(
            ordinary.message(),
            "User callback panicked with a non-string payload"
        );
        let prepared = pool.try_reserve()?.capture(Box::new(PanickingPayload {
            drops: Arc::clone(&drops),
            nested: true,
        }));
        assert_eq!(drops.load(Ordering::SeqCst), 4);
        assert_eq!(prepared.kind(), ordinary.kind());
        assert_eq!(prepared.message(), ordinary.message());
        // The non-string diagnostic returns its unused prepared cell.
        drop(pool.try_reserve()?);
        Ok(())
    }
}
