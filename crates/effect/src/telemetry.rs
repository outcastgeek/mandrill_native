//! Tracing, logging, and diagnostic capability contracts.

use crate::internal::runtime::{self};
use crate::internal::runtime_storage::Once;
use crate::memory::{FramePool, MemoryError, SharedFrameValue};
use crate::{Clock, Defect, Effect, EffectConstruction, Exit, HasClock, PrimaryOutcomeRef};
use std::collections::{BTreeMap, VecDeque};
use std::num::NonZeroUsize;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::sync::{Arc, Mutex};
use std::time::Duration;

mod prepared_diagnostics;
mod prepared_trace;
pub use prepared_diagnostics::{
    PreparedDiagnostic, PreparedDiagnosticCapacity, PreparedDiagnosticError,
    PreparedDiagnosticSnapshot, PreparedDiagnostics,
};
pub use prepared_trace::{
    PreparedTraceAnnotations, PreparedTraceCapacity, PreparedTraceContext, PreparedTracePool,
};

/// Type alias for annotations in telemetry.
pub type Annotations = BTreeMap<Arc<str>, Arc<str>>;
static EMPTY_ANNOTATIONS: Annotations = Annotations::new();
/// Immutable shared annotations carried through execution context; Debug reports only entry count and never exposes annotation values.
#[derive(Default)]
pub enum SharedAnnotations {
    #[default]
    /// No value is present.
    Empty,
    /// Other observers still retain a shared view of the outcome. Contains `Arc<Annotations>`.
    Shared(Arc<Annotations>),
    /// Immutable annotations retained in the caller's selected frame.
    Regional(SharedFrameValue<Annotations>),
}
impl SharedAnnotations {
    #[must_use]
    /// Construct a `SharedAnnotations` from its required inputs and explicit policies.
    ///
    /// # Parameters
    /// - `annotations` (`Annotations`): The annotations supplied to this operation.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn new(annotations: Annotations) -> Self {
        if annotations.is_empty() {
            Self::Empty
        } else {
            Self::Shared(Arc::new(annotations))
        }
    }

    /// Retain an initialized annotation frame without building a heap owner.
    #[must_use]
    pub fn from_prepared_owner(annotations: SharedFrameValue<Annotations>) -> Self {
        if annotations.value().is_empty() {
            Self::Empty
        } else {
            Self::Regional(annotations)
        }
    }

    /// Share this annotation owner with checked regional reference counts.
    ///
    /// # Errors
    /// Returns a memory error if retaining regional annotation ownership fails. Empty and ordinary shared annotations keep their existing representation.
    pub fn try_clone(&self) -> Result<Self, crate::memory::MemoryError> {
        Ok(match self {
            Self::Empty => Self::Empty,
            Self::Shared(annotations) => Self::Shared(Arc::clone(annotations)),
            Self::Regional(annotations) => Self::Regional(annotations.try_clone()?),
        })
    }
}

fn redact_annotations(
    frames: Option<&FramePool<'static>>,
    redact: impl FnOnce() -> Result<Annotations, Defect>,
) -> Result<SharedAnnotations, Defect> {
    let Some(frames) = frames else {
        return redact().map(SharedAnnotations::new);
    };
    let reserved = frames
        .reserve()
        .map_err(|_| Defect::from(crate::LibraryDefect::ProviderCapacityFull))?;
    let value = redact()?;
    Ok(SharedAnnotations::from_prepared_owner(
        reserved.initialize_shared(value),
    ))
}
impl AsRef<Annotations> for SharedAnnotations {
    ///
    /// # Returns
    /// Type: `&Annotations`.
    fn as_ref(&self) -> &Annotations {
        match self {
            Self::Empty => &EMPTY_ANNOTATIONS,
            Self::Shared(annotations) => annotations,
            Self::Regional(annotations) => annotations.value(),
        }
    }
}
impl std::ops::Deref for SharedAnnotations {
    /// Type alias for target in telemetry.
    type Target = Annotations;
    ///
    /// # Returns
    /// Type: `&Annotations`.
    fn deref(&self) -> &Annotations {
        self.as_ref()
    }
}
impl std::fmt::Debug for SharedAnnotations {
    ///
    /// # Parameters
    /// - `f` (`&mut std::fmt::Formatter<'_>`): The f supplied to this operation.
    ///
    /// # Returns
    /// Type: `std::fmt::Result`.
    /// Returns `std::fmt::Result`.
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("SharedAnnotations")
            .field("entries", &self.len())
            .finish()
    }
}

#[derive(Clone)]
/// Stable identity used by telemetry operations.
pub struct SpanId(SpanIdText);

#[derive(Clone)]
enum SpanIdText {
    Shared(Arc<str>),
    Decimal([u8; 20]),
}
impl SpanId {
    #[must_use]
    /// Construct a `SpanId` from its required inputs and explicit policies.
    ///
    /// # Parameters
    /// - `id` (`impl Into<Arc<str>>`): Stable identity of the selected record or operation.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn new(id: impl Into<Arc<str>>) -> Self {
        Self(SpanIdText::Shared(id.into()))
    }
    /// Retain a native numeric span identity in line, with the same textual
    /// equality and hash as an equivalent shared decimal identity.
    #[must_use]
    pub fn from_u64(id: u64) -> Self {
        let mut number = std::fmt::NumBuffer::new();
        let text = id.format_into(&mut number);
        let mut bytes = [0; 20];
        bytes
            .split_at_mut(text.len())
            .0
            .copy_from_slice(text.as_bytes());
        Self(SpanIdText::Decimal(bytes))
    }

    #[must_use]
    /// Borrow the textual representation without allocating a new string.
    ///
    /// # Returns
    /// Type: `&str`.
    pub fn as_str(&self) -> &str {
        match &self.0 {
            SpanIdText::Shared(text) => text,
            SpanIdText::Decimal(text) => str::from_utf8(text)
                .unwrap_or_default()
                .trim_end_matches('\0'),
        }
    }
}
impl std::borrow::Borrow<str> for SpanId {
    fn borrow(&self) -> &str {
        self.as_str()
    }
}
impl PartialEq for SpanId {
    fn eq(&self, other: &Self) -> bool {
        self.as_str() == other.as_str()
    }
}
impl Eq for SpanId {}
impl std::hash::Hash for SpanId {
    fn hash<H: std::hash::Hasher>(&self, state: &mut H) {
        std::hash::Hash::hash(self.as_str(), state);
    }
}
impl std::fmt::Debug for SpanId {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter
            .debug_tuple("SpanId")
            .field(&self.as_str())
            .finish()
    }
}
#[derive(Default, Debug)]
/// The active span identity and annotations carried with a running Effect and its children.
pub struct TraceContext {
    /// Immutable metadata propagated with this operation. Type: `SharedAnnotations`.
    pub annotations: SharedAnnotations,
    /// Active parent span, if one exists. Type: `Option<SpanId>`.
    pub span: Option<SpanId>,
}
impl TraceContext {
    /// Capture the span and immutable annotation owners without losing refusal.
    ///
    /// # Errors
    /// Returns a memory error if retaining the annotation owner fails.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            annotations: self.annotations.try_clone()?,
            span: self.span.clone(),
        })
    }
}

// Context sharing may defer admission, but no callback may read this capture
// before checking it. Plain public TraceContext/SharedAnnotations remain valid
// readable values; refusal never manufactures an empty annotation view.
#[derive(Debug)]
/// Captured trace ownership or the exact retention refusal to check before use.
pub struct TraceSnapshot(Result<TraceContext, MemoryError>);
impl TraceSnapshot {
    /// Capture a context whose annotation owner is already admitted.
    pub(crate) const fn new(trace: TraceContext) -> Self {
        Self(Ok(trace))
    }
    /// Attempt to retain the current context, preserving any refusal.
    pub(crate) fn capture(trace: &TraceContext) -> Self {
        Self(trace.try_clone())
    }
    /// Borrow the captured context only if retention succeeded.
    pub(crate) fn borrow(&self) -> Result<&TraceContext, MemoryError> {
        self.0.as_ref().map_err(|error| *error)
    }
    /// Retain another context owner or propagate the stored admission refusal.
    pub(crate) fn retain(&self) -> Result<TraceContext, MemoryError> {
        self.borrow()?.try_clone()
    }
}
impl Clone for TraceSnapshot {
    fn clone(&self) -> Self {
        Self(self.retain())
    }
}
impl Default for TraceSnapshot {
    fn default() -> Self {
        Self::new(TraceContext::default())
    }
}
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
/// Severity used to filter application log events before they reach a backend.
pub enum LogLevel {
    /// Debug-level diagnostic detail.
    Debug,
    /// Informational application event.
    Info,
    /// Warning that may need operator attention.
    Warn,
    /// The value is an expected application error.
    Error,
}
/// A message, level, and captured trace context passed to the configured logger.
pub struct LogEvent {
    /// Severity used to filter and emit this log event. Type: `LogLevel`.
    pub level: LogLevel,
    /// Text emitted by the logger. Type: `Arc<str>`.
    pub message: Arc<str>,
    /// Captured span and annotation context. Type: `TraceContext`.
    pub context: TraceContext,
}
/// Borrowed log metadata valid for the duration of a prepared backend call.
/// Annotation Debug reveals only entry counts, as with ordinary shared context.
pub struct PreparedLogEvent<'a> {
    /// Severity selected by the logging operation.
    pub level: LogLevel,
    /// Borrowed message text valid for this backend call.
    pub message: &'a str,
    /// Borrowed prepared annotations and active span context.
    pub context: &'a PreparedTraceContext,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
/// Explicit resource bounds for telemetry.
pub enum DiagnosticCapacity {
    /// No explicit capacity bound is imposed.
    Unbounded,
    /// The supplied positive capacity bound is enforced. Contains `NonZeroUsize`.
    Bounded(NonZeroUsize),
}
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
/// The policy for retaining diagnostics when a bounded diagnostic buffer is full.
pub enum DiagnosticOverflow {
    /// Discard the oldest buffered diagnostic to retain the new one.
    DiscardOldest,
    /// Discard the incoming diagnostic and retain older entries.
    DiscardNewest,
}
/// Typed diagnostic state used by telemetry.
struct DiagnosticState {
    entries: VecDeque<Defect>,
    discarded: usize,
}
#[derive(Clone)]
/// A separately retained channel for instrumentation defects that must not replace an application outcome.
pub struct Diagnostics {
    state: Arc<Mutex<DiagnosticState>>,
    capacity: DiagnosticCapacity,
    overflow: DiagnosticOverflow,
}
impl Diagnostics {
    #[must_use]
    /// Construct a `Diagnostics` from its required inputs and explicit policies.
    ///
    /// # Parameters
    /// - `capacity` (`DiagnosticCapacity`): The caller-supplied capacity bound.
    /// - `overflow` (`DiagnosticOverflow`): Behavior when the configured buffer capacity is full.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn new(capacity: DiagnosticCapacity, overflow: DiagnosticOverflow) -> Self {
        Self {
            state: Arc::new(Mutex::new(DiagnosticState {
                entries: VecDeque::new(),
                discarded: usize::default(),
            })),
            capacity,
            overflow,
        }
    }
    /// Retain a diagnostic defect under this buffer’s capacity and overflow policy.
    ///
    /// # Parameters
    /// - `defect` (`Defect`): The defect supplied to this operation.
    ///
    /// # Returns
    /// Type: `()`.
    pub fn record(&self, defect: Defect) {
        let mut state = self
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if let DiagnosticCapacity::Bounded(capacity) = self.capacity
            && state.entries.len() == capacity.get()
        {
            state.discarded = state.discarded.saturating_add(NonZeroUsize::MIN.get());
            match self.overflow {
                DiagnosticOverflow::DiscardOldest => {
                    drop(state.entries.pop_front());
                }
                DiagnosticOverflow::DiscardNewest => return,
            }
        }
        state.entries.push_back(defect);
    }
    #[must_use]
    /// Wait for accepted work to settle and collect retained outcomes.
    ///
    /// # Returns
    /// Type: `Vec<Defect>`.
    pub fn drain(&self) -> Vec<Defect> {
        let entries = {
            let mut state = self
                .state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            std::mem::take(&mut state.entries)
        };
        entries.into()
    }
    #[must_use]
    /// Count diagnostic events discarded after the buffer reached capacity.
    ///
    /// # Returns
    /// Type: `usize`.
    pub fn discarded(&self) -> usize {
        self.state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .discarded
    }
    ///
    /// # Type parameters
    /// - `T`: Stored or transferred value type.
    ///
    /// # Parameters
    /// - `callback` (`impl FnOnce() -> Result<T, Defect>`): The callback invoked by this operation.
    ///
    /// # Returns
    /// Type: `Option<T>`.
    /// Returns the value when present, or `None`.
    fn isolate<T>(&self, callback: impl FnOnce() -> Result<T, Defect>) -> Option<T> {
        match catch_unwind(AssertUnwindSafe(callback)) {
            Ok(Ok(value)) => Some(value),
            Ok(Err(defect)) => {
                self.record(defect);
                None
            }
            Err(panic) => {
                self.record(Defect::from_panic(panic));
                None
            }
        }
    }
}

fn isolate_diagnostic<T>(
    ordinary: &Diagnostics,
    prepared: Option<&PreparedDiagnostics>,
    callback: impl FnOnce() -> Result<T, Defect>,
) -> Option<T> {
    match prepared {
        Some(prepared) => prepared.isolate(callback),
        None => ordinary.isolate(callback),
    }
}
// Each regional constructor installs its concrete tuple and matching projection
// together. The private fields prevent pairing an owner with another type's
// thunk; a borrow retains that exact immutable generation for its full lifetime.
enum SharedCallback<F: ?Sized> {
    Native(Arc<F>),
    Regional {
        owner: crate::memory::ErasedSharedFrame,
        borrow: fn(&crate::memory::ErasedSharedFrame) -> &F,
    },
}
impl<F: ?Sized> SharedCallback<F> {
    fn try_clone(&self) -> Result<Self, crate::memory::MemoryError> {
        Ok(match self {
            Self::Native(value) => Self::Native(Arc::clone(value)),
            Self::Regional { owner, borrow } => Self::Regional {
                owner: owner.try_clone()?,
                borrow: *borrow,
            },
        })
    }
}
impl<F: ?Sized> std::ops::Deref for SharedCallback<F> {
    type Target = F;
    fn deref(&self) -> &F {
        match self {
            Self::Native(value) => value,
            Self::Regional { owner, borrow } => borrow(owner),
        }
    }
}

/// Type alias for redact in telemetry.
type Redact = SharedCallback<dyn Fn(&Annotations) -> Result<Annotations, Defect> + Send + Sync>;
/// Type alias for write log in telemetry.
type WriteLog = SharedCallback<dyn Fn(&LogEvent) -> Result<(), Defect> + Send + Sync>;
/// Type alias for start span in telemetry.
type StartSpan = SharedCallback<dyn Fn(&SpanStart) -> Result<Option<SpanId>, Defect> + Send + Sync>;
/// Type alias for finish span in telemetry.
type FinishSpan = SharedCallback<dyn Fn(&SpanFinish) -> Result<(), Defect> + Send + Sync>;
/// An environment-supplied logger that filters, redacts, and forwards events to its backend.
pub struct Logger {
    minimum: LogLevel,
    backend: LogBackend,
    diagnostics: Diagnostics,
    prepared_diagnostics: Option<PreparedDiagnostics>,
}
enum LogBackend {
    Ordinary {
        redact: Redact,
        write: WriteLog,
        annotation_frames: Option<FramePool<'static>>,
    },
    Prepared(RegionalLogBackend),
}
struct RegionalLogBackend {
    owner: crate::memory::SharedRuntimeFrame,
    borrow: fn(&crate::memory::SharedRuntimeFrame) -> &dyn PreparedLogging,
}
impl RegionalLogBackend {
    fn value(&self) -> &dyn PreparedLogging {
        (self.borrow)(&self.owner)
    }
    fn try_clone(&self) -> Result<Self, crate::memory::MemoryError> {
        Ok(Self {
            owner: self.owner.try_clone()?,
            borrow: self.borrow,
        })
    }
}

trait PreparedLogging: Send + Sync {
    fn pool(&self) -> &PreparedTracePool;
    fn redact(
        &self,
        source: &PreparedTraceContext,
        output: &mut PreparedTraceAnnotations<'_>,
    ) -> Result<(), Defect>;
    fn write(&self, event: &PreparedLogEvent<'_>) -> Result<(), Defect>;
}
struct PreparedLogBackend<R, W> {
    pool: PreparedTracePool,
    redact: R,
    write: W,
}
impl<R, W> PreparedLogging for PreparedLogBackend<R, W>
where
    R: Fn(&PreparedTraceContext, &mut PreparedTraceAnnotations<'_>) -> Result<(), Defect>
        + Send
        + Sync,
    W: Fn(&PreparedLogEvent<'_>) -> Result<(), Defect> + Send + Sync,
{
    fn pool(&self) -> &PreparedTracePool {
        &self.pool
    }
    fn redact(
        &self,
        source: &PreparedTraceContext,
        output: &mut PreparedTraceAnnotations<'_>,
    ) -> Result<(), Defect> {
        (self.redact)(source, output)
    }
    fn write(&self, event: &PreparedLogEvent<'_>) -> Result<(), Defect> {
        (self.write)(event)
    }
}

impl Logger {
    #[must_use]
    /// Construct a `Logger` from its required inputs and explicit policies.
    ///
    /// # Parameters
    /// - `minimum` (`LogLevel`): Lower bound enforced by this policy.
    /// - `diagnostics` (`Diagnostics`): Separate sink for instrumentation or provider failures.
    /// - `redact` (`impl Fn(&Annotations) -> Result<Annotations, Defect> + Send + Sync + 'static`): The redact supplied to this operation.
    /// - `write` (`impl Fn(&LogEvent) -> Result<(), Defect> + Send + Sync + 'static`): The write supplied to this operation.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn new(
        minimum: LogLevel,
        diagnostics: Diagnostics,
        redact: impl Fn(&Annotations) -> Result<Annotations, Defect> + Send + Sync + 'static,
        write: impl Fn(&LogEvent) -> Result<(), Defect> + Send + Sync + 'static,
    ) -> Self {
        Self {
            minimum,
            backend: LogBackend::Ordinary {
                redact: SharedCallback::Native(Arc::new(redact)),
                write: SharedCallback::Native(Arc::new(write)),
                annotation_frames: None,
            },
            diagnostics,
            prepared_diagnostics: None,
        }
    }

    /// Admit the redactor and writer controls in the selected caller frames.
    /// Each active redaction also needs one frame for its returned annotations.
    ///
    /// # Errors
    /// Returns a memory error if the selected frames cannot admit the callback tuple or its required owner and frame-pool retains.
    pub fn new_with_storage<R, W>(
        frames: &crate::memory::FramePool<'static>,
        minimum: LogLevel,
        diagnostics: Diagnostics,
        redact: R,
        write: W,
    ) -> Result<Self, crate::memory::MemoryError>
    where
        R: Fn(&Annotations) -> Result<Annotations, Defect> + Send + Sync + 'static,
        W: Fn(&LogEvent) -> Result<(), Defect> + Send + Sync + 'static,
    {
        let owner = frames
            .reserve()?
            .initialize_shared((redact, write))
            .into_erased();
        Ok(Self {
            minimum,
            diagnostics,
            prepared_diagnostics: None,
            backend: LogBackend::Ordinary {
                redact: SharedCallback::Regional {
                    owner: owner.try_clone()?,
                    borrow: |owner| {
                        // SAFETY: this constructor initialized the owner as (R,W).
                        // The paired projection only borrows that exact tuple; the
                        // returned callback cannot outlive its retained owner borrow.
                        unsafe {
                            &owner.typed_ref_unchecked::<(R, W)>().0
                                as &(
                                     dyn Fn(&Annotations) -> Result<Annotations, Defect>
                                         + Send
                                         + Sync
                                 )
                        }
                    },
                },
                write: SharedCallback::Regional {
                    owner,
                    borrow: |owner| {
                        // SAFETY: this constructor initialized the owner as (R,W).
                        // The paired projection only borrows that exact tuple; the
                        // returned callback cannot outlive its retained owner borrow.
                        unsafe {
                            &owner.typed_ref_unchecked::<(R, W)>().1
                                as &(dyn Fn(&LogEvent) -> Result<(), Defect> + Send + Sync)
                        }
                    },
                },
                annotation_frames: Some(frames.try_clone()?),
            },
        })
    }

    /// Exact backend payload layout for the selected callbacks and trace pool.
    /// Captured pointees and diagnostics retain their own explicit policies.
    #[must_use]
    pub const fn prepared_layout<R, W>(_redact: &R, _write: &W) -> std::alloc::Layout
    where
        R: Fn(&PreparedTraceContext, &mut PreparedTraceAnnotations<'_>) -> Result<(), Defect>
            + Send
            + Sync
            + 'static,
        W: Fn(&PreparedLogEvent<'_>) -> Result<(), Defect> + Send + Sync + 'static,
    {
        std::alloc::Layout::new::<PreparedLogBackend<R, W>>()
    }

    /// Select an explicitly provisioned regional backend. The caller's frame
    /// stores the pool and callbacks without allocating shared heap owners.
    /// Emission needs two simultaneously available snapshot slots: input and
    /// redacted output. Redaction must apply the application's selected policy.
    ///
    /// # Errors
    /// Returns a memory error if the selected frame pool cannot admit the prepared logging backend.
    pub fn new_prepared<R, W>(
        frames: &crate::memory::FramePool<'static>,
        minimum: LogLevel,
        diagnostics: Diagnostics,
        pool: PreparedTracePool,
        redact: R,
        write: W,
    ) -> Result<Self, crate::memory::MemoryError>
    where
        R: Fn(&PreparedTraceContext, &mut PreparedTraceAnnotations<'_>) -> Result<(), Defect>
            + Send
            + Sync
            + 'static,
        W: Fn(&PreparedLogEvent<'_>) -> Result<(), Defect> + Send + Sync + 'static,
    {
        fn borrow<R, W>(owner: &crate::memory::SharedRuntimeFrame) -> &dyn PreparedLogging
        where
            R: Fn(&PreparedTraceContext, &mut PreparedTraceAnnotations<'_>) -> Result<(), Defect>
                + Send
                + Sync
                + 'static,
            W: Fn(&PreparedLogEvent<'_>) -> Result<(), Defect> + Send + Sync + 'static,
        {
            // SAFETY: this function is installed only with the frame containing
            // this exact immutable backend. The borrowed owner retains it.
            unsafe { owner.pointer().cast::<PreparedLogBackend<R, W>>().as_ref() }
        }
        let reservation = frames.reserve::<PreparedLogBackend<R, W>>()?;
        Ok(Self {
            minimum,
            backend: LogBackend::Prepared(RegionalLogBackend {
                owner: reservation.share(PreparedLogBackend {
                    pool,
                    redact,
                    write,
                }),
                borrow: borrow::<R, W>,
            }),
            diagnostics,
            prepared_diagnostics: None,
        })
    }

    /// Retain the same backend, returning regional owner-count refusal instead
    /// of an infallible alias operation. Environments may also share their owner.
    ///
    /// # Errors
    /// Returns a memory error if retaining the selected backend callbacks or annotation frame pool fails.
    pub fn try_clone(&self) -> Result<Self, crate::memory::MemoryError> {
        let backend = match &self.backend {
            LogBackend::Ordinary {
                redact,
                write,
                annotation_frames,
            } => LogBackend::Ordinary {
                redact: redact.try_clone()?,
                write: write.try_clone()?,
                annotation_frames: annotation_frames
                    .as_ref()
                    .map(FramePool::try_clone)
                    .transpose()?,
            },
            LogBackend::Prepared(backend) => LogBackend::Prepared(backend.try_clone()?),
        };
        Ok(Self {
            minimum: self.minimum,
            backend,
            diagnostics: self.diagnostics.clone(),
            prepared_diagnostics: self
                .prepared_diagnostics
                .as_ref()
                .map(PreparedDiagnostics::try_clone)
                .transpose()?,
        })
    }

    /// Test the configured threshold before acquiring caller formatting storage.
    #[must_use]
    pub fn enabled(&self, level: LogLevel) -> bool {
        level >= self.minimum
    }

    /// Emit borrowed metadata through the selected regional backend. Inherited
    /// span and annotations are retained, then overlays replace matching keys.
    /// Filtered events acquire no slots. Storage refusal is an explicit error;
    /// redactor/backend defects retain the ordinary diagnostic isolation policy.
    /// An ordinary-only logger returns `UnsupportedRunContract` without emission.
    ///
    /// # Errors
    /// Returns `UnsupportedRunContract` for an ordinary-only backend, or a memory error if input capture or redacted output exceeds the selected snapshot capacity.
    pub fn emit_prepared(
        &self,
        level: LogLevel,
        message: &str,
        inherited: Option<&TraceContext>,
        annotations: &[(&str, &str)],
    ) -> Result<(), crate::memory::MemoryError> {
        let LogBackend::Prepared(backend) = &self.backend else {
            return Err(crate::memory::MemoryError::UnsupportedRunContract);
        };
        if level < self.minimum {
            return Ok(());
        }
        let backend = backend.value();
        let input = backend
            .pool()
            .try_store_with_context(inherited, annotations)?;
        let mut storage_error = None;
        let redacted = isolate_diagnostic(
            &self.diagnostics,
            self.prepared_diagnostics.as_ref(),
            || match backend
                .pool()
                .try_write(input.span(), |output| backend.redact(&input, output))
            {
                Ok((snapshot, result)) => result.map(|()| Some(snapshot)),
                Err(error) => {
                    storage_error = Some(error);
                    Ok(None)
                }
            },
        )
        .flatten();
        if let Some(error) = storage_error {
            return Err(error);
        }
        if let Some(context) = redacted {
            let event = PreparedLogEvent {
                level,
                message,
                context: &context,
            };
            let _ = isolate_diagnostic(
                &self.diagnostics,
                self.prepared_diagnostics.as_ref(),
                || backend.write(&event),
            );
        }
        Ok(())
    }

    /// Route logging instrumentation failures to the selected regional sink.
    #[must_use]
    pub fn with_prepared_diagnostics(mut self, diagnostics: PreparedDiagnostics) -> Self {
        self.prepared_diagnostics = Some(diagnostics);
        self
    }

    /// Borrow the selected regional instrumentation sink, when configured.
    #[must_use]
    pub const fn prepared_diagnostics(&self) -> Option<&PreparedDiagnostics> {
        self.prepared_diagnostics.as_ref()
    }
    #[must_use]
    /// # Returns
    /// Type: `&Diagnostics`.
    /// Borrow the diagnostic reporting policy associated with this tracer.
    pub const fn diagnostics(&self) -> &Diagnostics {
        &self.diagnostics
    }
    /// Filter and forward a log event while retaining backend defects as diagnostics.
    ///
    /// # Parameters
    /// - `event` (`LogEvent`): Typed event identity and payload submitted to the journal.
    ///
    /// # Returns
    /// Type: `()`.
    pub fn emit(&self, mut event: LogEvent) {
        if event.level < self.minimum {
            return;
        }
        match &self.backend {
            LogBackend::Ordinary {
                redact,
                write,
                annotation_frames,
            } => {
                if let Some(annotations) = isolate_diagnostic(
                    &self.diagnostics,
                    self.prepared_diagnostics.as_ref(),
                    || {
                        redact_annotations(annotation_frames.as_ref(), || {
                            redact(&event.context.annotations)
                        })
                    },
                ) {
                    event.context.annotations = annotations;
                    let _ = isolate_diagnostic(
                        &self.diagnostics,
                        self.prepared_diagnostics.as_ref(),
                        || write(&event),
                    );
                }
            }
            LogBackend::Prepared(_) => {
                if self
                    .emit_prepared(event.level, &event.message, Some(&event.context), &[])
                    .is_err()
                {
                    let _ = isolate_diagnostic(
                        &self.diagnostics,
                        self.prepared_diagnostics.as_ref(),
                        || Err::<(), _>(crate::LibraryDefect::ProviderCapacityFull.into()),
                    );
                }
            }
        }
    }
}
/// Selects the logging capability supplied by an application environment.
pub trait HasLogger {
    /// # Returns
    /// Type: `&Logger`.
    fn logger(&self) -> &Logger;
}
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
/// The terminal status recorded when a tracing span finishes.
pub enum SpanOutcome {
    /// The operation completed successfully.
    Succeeded,
    /// The operation completed with a failure.
    Failed,
    /// The operation ended in a defect outside its expected-error channel.
    Defected,
    /// Execution was interrupted.
    Interrupted,
    /// The owner was lost before the operation settled.
    Abandoned,
}
/// The name, parent, and context needed to begin a span.
pub struct SpanStart {
    /// The stable name identifying this value. Type: `Arc<str>`.
    pub name: Arc<str>,
    /// Identity of the parent operation or span. Type: `Option<SpanId>`.
    pub parent: Option<SpanId>,
    /// Immutable metadata propagated with this operation. Type: `SharedAnnotations`.
    pub annotations: SharedAnnotations,
    /// Time associated with this transition. Type: `Duration`.
    pub time: Duration,
}
/// The span identity and terminal status delivered to a tracing backend.
pub struct SpanFinish {
    /// Stable identity of this record. Type: `SpanId`.
    pub id: SpanId,
    /// The recorded outcome of this operation. Type: `SpanOutcome`.
    pub outcome: SpanOutcome,
    /// Whether protected cleanup reported a failure. Type: `bool`.
    pub cleanup_failed: bool,
    /// Time associated with this transition. Type: `Duration`.
    pub time: Duration,
}
/// An environment-supplied span service that records begin and end events.
pub struct Tracer {
    redact: Option<Redact>,
    annotation_frames: Option<FramePool<'static>>,
    start: StartSpan,
    finish: FinishSpan,
    diagnostics: Diagnostics,
    prepared_diagnostics: Option<PreparedDiagnostics>,
}

impl Tracer {
    #[must_use]
    /// Construct a `Tracer` from its required inputs and explicit policies.
    ///
    /// # Parameters
    /// - `diagnostics` (`Diagnostics`): Separate sink for instrumentation or provider failures.
    /// - `redact` (`impl Fn(&Annotations) -> Result<Annotations, Defect> + Send + Sync + 'static`): The redact supplied to this operation.
    /// - `start` (`impl Fn(&SpanStart) -> Result<Option<SpanId>, Defect> + Send + Sync + 'static`): The start supplied to this operation.
    /// - `finish` (`impl Fn(&SpanFinish) -> Result<(), Defect> + Send + Sync + 'static`): Continuation receiving the complete terminal outcome.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn new(
        diagnostics: Diagnostics,
        redact: impl Fn(&Annotations) -> Result<Annotations, Defect> + Send + Sync + 'static,
        start: impl Fn(&SpanStart) -> Result<Option<SpanId>, Defect> + Send + Sync + 'static,
        finish: impl Fn(&SpanFinish) -> Result<(), Defect> + Send + Sync + 'static,
    ) -> Self {
        Self {
            diagnostics,
            prepared_diagnostics: None,
            redact: Some(SharedCallback::Native(Arc::new(redact))),
            annotation_frames: None,
            start: SharedCallback::Native(Arc::new(start)),
            finish: SharedCallback::Native(Arc::new(finish)),
        }
    }
    /// # Returns
    /// Type: `&Diagnostics`.
    /// Construct ordinary span callbacks in caller-provided shared storage.
    /// Each active redaction also needs one frame for its returned annotations.
    ///
    /// # Errors
    /// Returns a memory error if the selected frames cannot admit the callback tuple or its required owner and frame-pool retains.
    pub fn new_with_storage<R, S, F>(
        frames: &crate::memory::FramePool<'static>,
        diagnostics: Diagnostics,
        redact: R,
        start: S,
        finish: F,
    ) -> Result<Self, crate::memory::MemoryError>
    where
        R: Fn(&Annotations) -> Result<Annotations, Defect> + Send + Sync + 'static,
        S: Fn(&SpanStart) -> Result<Option<SpanId>, Defect> + Send + Sync + 'static,
        F: Fn(&SpanFinish) -> Result<(), Defect> + Send + Sync + 'static,
    {
        let owner = frames
            .reserve()?
            .initialize_shared((redact, start, finish))
            .into_erased();
        Ok(Self {
            diagnostics,
            prepared_diagnostics: None,
            annotation_frames: Some(frames.try_clone()?),
            redact: Some(SharedCallback::Regional {
                owner: owner.try_clone()?,
                borrow: |owner| {
                    // SAFETY: this constructor initialized the owner as (R,S,F).
                    // The paired projection only borrows that exact tuple; the
                    // returned callback cannot outlive its retained owner borrow.
                    unsafe {
                        &owner.typed_ref_unchecked::<(R, S, F)>().0
                            as &(dyn Fn(&Annotations) -> Result<Annotations, Defect> + Send + Sync)
                    }
                },
            }),
            start: SharedCallback::Regional {
                owner: owner.try_clone()?,
                borrow: |owner| {
                    // SAFETY: this constructor initialized the owner as (R,S,F).
                    // The paired projection only borrows that exact tuple; the
                    // returned callback cannot outlive its retained owner borrow.
                    unsafe {
                        &owner.typed_ref_unchecked::<(R, S, F)>().1
                            as &(dyn Fn(&SpanStart) -> Result<Option<SpanId>, Defect> + Send + Sync)
                    }
                },
            },
            finish: SharedCallback::Regional {
                owner,
                borrow: |owner| {
                    // SAFETY: this constructor initialized the owner as (R,S,F).
                    // The paired projection only borrows that exact tuple; the
                    // returned callback cannot outlive its retained owner borrow.
                    unsafe {
                        &owner.typed_ref_unchecked::<(R, S, F)>().2
                            as &(dyn Fn(&SpanFinish) -> Result<(), Defect> + Send + Sync)
                    }
                },
            },
        })
    }
    ///
    /// # Errors
    /// Returns a memory error if the selected frames cannot admit the callback tuple or its required retained owner.
    pub fn new_with_start_with_storage<S, F>(
        frames: &crate::memory::FramePool<'static>,
        diagnostics: Diagnostics,
        start: S,
        finish: F,
    ) -> Result<Self, crate::memory::MemoryError>
    where
        S: Fn(&SpanStart) -> Result<Option<SpanId>, Defect> + Send + Sync + 'static,
        F: Fn(&SpanFinish) -> Result<(), Defect> + Send + Sync + 'static,
    {
        let owner = frames
            .reserve()?
            .initialize_shared((start, finish))
            .into_erased();
        Ok(Self {
            diagnostics,
            prepared_diagnostics: None,
            redact: None,
            annotation_frames: None,
            start: SharedCallback::Regional {
                owner: owner.try_clone()?,
                borrow: |owner| {
                    // SAFETY: this constructor initialized the owner as (S,F).
                    // The paired projection only borrows that exact tuple; the
                    // returned callback cannot outlive its retained owner borrow.
                    unsafe {
                        &owner.typed_ref_unchecked::<(S, F)>().0
                            as &(dyn Fn(&SpanStart) -> Result<Option<SpanId>, Defect> + Send + Sync)
                    }
                },
            },
            finish: SharedCallback::Regional {
                owner,
                borrow: |owner| {
                    // SAFETY: this constructor initialized the owner as (S,F).
                    // The paired projection only borrows that exact tuple; the
                    // returned callback cannot outlive its retained owner borrow.
                    unsafe {
                        &owner.typed_ref_unchecked::<(S, F)>().1
                            as &(dyn Fn(&SpanFinish) -> Result<(), Defect> + Send + Sync)
                    }
                },
            },
        })
    }
    ///
    /// # Errors
    /// Returns a memory error if retaining a selected callback or annotation frame pool fails.
    pub fn try_clone(&self) -> Result<Self, crate::memory::MemoryError> {
        Ok(Self {
            redact: self
                .redact
                .as_ref()
                .map(SharedCallback::try_clone)
                .transpose()?,
            annotation_frames: self
                .annotation_frames
                .as_ref()
                .map(FramePool::try_clone)
                .transpose()?,
            start: self.start.try_clone()?,
            finish: self.finish.try_clone()?,
            diagnostics: self.diagnostics.clone(),
            prepared_diagnostics: self
                .prepared_diagnostics
                .as_ref()
                .map(PreparedDiagnostics::try_clone)
                .transpose()?,
        })
    }

    #[must_use]
    /// Borrow this tracer backend diagnostic policy.
    pub const fn diagnostics(&self) -> &Diagnostics {
        &self.diagnostics
    }

    /// Use a backend start that acquires its own storage before redacting.
    /// The callback receives the original annotations and must apply its
    /// selected redaction before sending any metadata to a native sink.
    #[must_use]
    pub fn new_with_start(
        diagnostics: Diagnostics,
        start: impl Fn(&SpanStart) -> Result<Option<SpanId>, Defect> + Send + Sync + 'static,
        finish: impl Fn(&SpanFinish) -> Result<(), Defect> + Send + Sync + 'static,
    ) -> Self {
        Self {
            diagnostics,
            prepared_diagnostics: None,
            redact: None,
            annotation_frames: None,
            start: SharedCallback::Native(Arc::new(start)),
            finish: SharedCallback::Native(Arc::new(finish)),
        }
    }

    /// Route span instrumentation failures to the selected regional sink.
    #[must_use]
    pub fn with_prepared_diagnostics(mut self, diagnostics: PreparedDiagnostics) -> Self {
        self.prepared_diagnostics = Some(diagnostics);
        self
    }

    /// Borrow the selected regional instrumentation sink, when configured.
    #[must_use]
    pub const fn prepared_diagnostics(&self) -> Option<&PreparedDiagnostics> {
        self.prepared_diagnostics.as_ref()
    }

    fn isolate<T>(&self, callback: impl FnOnce() -> Result<T, Defect>) -> Option<T> {
        isolate_diagnostic(
            &self.diagnostics,
            self.prepared_diagnostics.as_ref(),
            callback,
        )
    }
    ///
    /// # Parameters
    /// - `start` (`SpanStart`): The start supplied to this operation.
    ///
    /// # Returns
    /// Type: `Option<SpanId>`.
    /// Returns the value when present, or `None`.
    fn begin(&self, mut start: SpanStart) -> Option<SpanId> {
        if let Some(redact) = &self.redact {
            start.annotations = self.isolate(|| {
                redact_annotations(self.annotation_frames.as_ref(), || {
                    redact(&start.annotations)
                })
            })?;
        }
        self.isolate(|| (self.start)(&start)).flatten()
    }
    ///
    /// # Parameters
    /// - `finish` (`&SpanFinish`): Continuation receiving the complete terminal outcome.
    ///
    /// # Returns
    /// Type: `()`.
    fn end(&self, finish: &SpanFinish) {
        let _ = self.isolate(|| (self.finish)(finish));
    }
}
/// Selects the tracing capability supplied by an application environment.
pub trait HasTracer {
    /// # Returns
    /// Type: `&Tracer`.
    fn tracer(&self) -> &Tracer;
}
impl<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static> Effect<A, E, R> {
    /// Return a value with the supplied annotations added to its context.
    ///
    /// # Type parameters
    /// - `A`: Application value type. Bound: `Send + 'static`.
    /// - `E`: Domain-error type. Bound: `Send + 'static`.
    /// - `R`: Environment type. Bound: `Send + Sync + 'static`.
    ///
    /// # Parameters
    /// - `annotations` (`Annotations`): The annotations supplied to this operation.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn annotate(self, annotations: Annotations) -> Self {
        let annotations = SharedAnnotations::new(annotations);
        Self::new(move |env, context, finish| {
            let mut merged = context.trace.annotations.as_ref().clone();
            merged.extend(
                annotations
                    .iter()
                    .map(|(key, value)| (Arc::clone(key), Arc::clone(value))),
            );
            let mut context = context;
            context.trace.annotations = SharedAnnotations::new(merged);
            self.clone().execute(env, context, finish)
        })
    }

    /// Install annotations with their shared owners in the selected storage.
    pub fn annotate_with_storage(
        self,
        storage: &EffectConstruction<R, E>,
        annotations: Annotations,
    ) -> Self {
        if annotations.is_empty() {
            return self;
        }
        let annotations = match storage.recipes.reserve::<Annotations>() {
            Ok(frame) => {
                SharedAnnotations::from_prepared_owner(frame.initialize_shared(annotations))
            }
            Err(error) => return Self::construction_refused(storage, error),
        };
        let bound = self.cleanup_bound();
        let on_capacity = storage.on_capacity;
        Self::new_in(storage, move |env, mut context, finish| {
            let prepare = || -> Result<_, MemoryError> {
                let program = self.try_clone_recipe()?;
                let inherited = context.trace.annotations.as_ref();
                let selected = if inherited.is_empty() {
                    annotations.try_clone()?
                } else {
                    let frame = context
                        .frames()
                        .ok_or(MemoryError::MissingRuntimeStorage)?
                        .reserve::<Annotations>()?;
                    let mut merged = inherited.clone();
                    merged.extend(
                        annotations
                            .iter()
                            .map(|(key, value)| (Arc::clone(key), Arc::clone(value))),
                    );
                    SharedAnnotations::from_prepared_owner(frame.initialize_shared(merged))
                };
                Ok((program, selected))
            };
            match prepare() {
                Ok((program, selected)) => {
                    context.trace.annotations = selected;
                    program.execute(env, context, finish)
                }
                Err(error) => finish
                    .call(runtime::capacity_failure(on_capacity, error))
                    .unwrap_or(runtime::Step::Done),
            }
        })
        .with_cleanup_bound(bound)
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> Effect<TraceContext, E, R> {
    /// Capture the current span and annotations for propagation to later work.
    ///
    /// # Type parameters
    /// - `E`: Domain-error type. Bound: `Send + 'static`.
    /// - `R`: Environment type. Bound: `Send + Sync + 'static`.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn trace_context() -> Self {
        Self::ready(|_, context| match context.trace.try_clone() {
            Ok(trace) => Exit::Success(trace),
            Err(error) => Exit::Die(Defect::from(error)),
        })
    }
}
impl<E: Send + 'static, R: HasLogger + Send + Sync + 'static> Effect<(), E, R> {
    /// Describe one log event with its level and message.
    ///
    /// # Type parameters
    /// - `E`: Domain-error type. Bound: `Send + 'static`.
    /// - `R`: Environment type. Bound: `HasLogger + Send + Sync + 'static`.
    ///
    /// # Parameters
    /// - `level` (`LogLevel`): The level supplied to this operation.
    /// - `message` (`impl Into<Arc<str>>`): Text or payload transferred to the selected consumer.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn log(level: LogLevel, message: impl Into<Arc<str>>) -> Self {
        let message = message.into();
        Self::ready(move |env, context| {
            let trace = match context.trace.try_clone() {
                Ok(trace) => trace,
                Err(error) => return Exit::Die(Defect::from(error)),
            };
            // A provider accessor is instrumentation too; isolate its unwind.
            if let Err(payload) = catch_unwind(AssertUnwindSafe(|| {
                env.logger().emit(LogEvent {
                    level,
                    message: Arc::clone(&message),
                    context: trace,
                });
            })) {
                crate::defect::retire_panic_payload(payload);
            }
            Exit::Success(())
        })
    }
}
/// Typed span guard used by telemetry.
///
/// # Type parameters
/// - `R`: Environment type. Bound or type: `HasTracer + HasClock + Send + Sync + 'static`.
struct ActiveSpan {
    id: SpanId,
    started: Duration,
}

// Own the environment whose borrow selected this exact tracer. No second
// provider lookup or callback-owner retention is needed during settlement.
struct TracerOwner<R: HasTracer + Send + Sync + 'static> {
    environment: Arc<R>,
    // None records a provider-lookup unwind before any span was begun.
    tracer: Option<std::ptr::NonNull<Tracer>>,
}
impl<R: HasTracer + Send + Sync + 'static> TracerOwner<R> {
    fn new(environment: Arc<R>) -> Self {
        let tracer = match catch_unwind(AssertUnwindSafe(|| {
            std::ptr::NonNull::from(environment.tracer())
        })) {
            Ok(tracer) => Some(tracer),
            Err(payload) => {
                crate::defect::retire_panic_payload(payload);
                None
            }
        };
        Self {
            environment,
            tracer,
        }
    }
    fn tracer(&self) -> Option<&Tracer> {
        // SAFETY: new captures the reference returned from this exact Arc<R>.
        // HasTracer ties that shared reference to R's borrow. Arc retains R at
        // a stable address through every access, including guard unwinding.
        // Both fields are private and never replaced; the returned borrow is
        // bounded by this owner, and no mutable tracer access is exposed.
        self.tracer.map(|tracer| unsafe { tracer.as_ref() })
    }
}
// SAFETY: the retained R is Send + Sync, and Tracer's callbacks and shared
// storage are Send + Sync. Moving this pair moves only Arc's handle, never R
// or its selected tracer; every projected access remains a shared borrow.
unsafe impl<R: HasTracer + Send + Sync + 'static> Send for TracerOwner<R> {}

struct SpanGuard<R: HasTracer + HasClock + Send + Sync + 'static> {
    owner: TracerOwner<R>,
    live: Option<ActiveSpan>,
}
impl<R: HasTracer + HasClock + Send + Sync + 'static> SpanGuard<R> {
    fn start(env: Arc<R>, trace: &mut TraceContext, name: &Arc<str>) -> Result<Self, MemoryError> {
        let annotations = trace.annotations.try_clone()?;
        let owner = TracerOwner::new(env);
        let live = match catch_unwind(AssertUnwindSafe(|| {
            let tracer = owner.tracer()?;
            let time = tracer.isolate(|| Ok(owner.environment.clock().now()))?;
            let id = tracer.begin(SpanStart {
                name: Arc::clone(name),
                parent: trace.span.clone(),
                annotations,
                time,
            })?;
            Some(ActiveSpan { id, started: time })
        })) {
            Ok(live) => live,
            Err(payload) => {
                crate::defect::retire_panic_payload(payload);
                None
            }
        };
        if let Some(span) = &live {
            trace.span = Some(span.id.clone());
        }
        Ok(Self { owner, live })
    }

    fn settle<A, E>(&mut self, outcome: &Exit<A, E>) {
        let status = match outcome.primary() {
            PrimaryOutcomeRef::Succeeded => SpanOutcome::Succeeded,
            PrimaryOutcomeRef::Failed(_) => SpanOutcome::Failed,
            PrimaryOutcomeRef::Defected(_) => SpanOutcome::Defected,
            PrimaryOutcomeRef::WasInterrupted => SpanOutcome::Interrupted,
        };
        self.finish(status, matches!(outcome, Exit::FinalizationFailed(_)));
    }

    ///
    /// # Parameters
    /// - `outcome` (`SpanOutcome`): Complete terminal outcome, including expected errors and cleanup failures.
    /// - `cleanup_failed` (`bool`): The cleanup failed supplied to this operation.
    ///
    /// # Returns
    /// Type: `()`.
    fn finish(&mut self, outcome: SpanOutcome, cleanup_failed: bool) {
        if let Some(ActiveSpan { id, started }) = self.live.take()
            && let Err(payload) = catch_unwind(AssertUnwindSafe(|| {
                let Some(tracer) = self.owner.tracer() else {
                    return;
                };
                // A clock failure is diagnostic. Retirement must still reach
                // the same backend even when it cannot get a fresh time sample.
                let time = tracer
                    .isolate(|| Ok(self.owner.environment.clock().now()))
                    .unwrap_or(started);
                tracer.end(&SpanFinish {
                    id,
                    outcome,
                    cleanup_failed,
                    time,
                });
            }))
        {
            crate::defect::retire_panic_payload(payload);
        }
    }
}
impl<R: HasTracer + HasClock + Send + Sync + 'static> Drop for SpanGuard<R> {
    ///
    /// # Returns
    /// Type: `()`.
    fn drop(&mut self) {
        self.finish(SpanOutcome::Abandoned, false);
    }
}
impl<A: Send + 'static, E: Send + 'static, R: HasTracer + HasClock + Send + Sync + 'static>
    Effect<A, E, R>
{
    /// Run this work inside a named tracing span and record its outcome.
    ///
    /// # Type parameters
    /// - `A`: Application value type. Bound: `Send + 'static`.
    /// - `E`: Domain-error type. Bound: `Send + 'static`.
    /// - `R`: Environment type. Bound: `HasTracer + HasClock + Send + Sync + 'static`.
    ///
    /// # Parameters
    /// - `name` (`impl Into<Arc<str>>`): Stable name used to register or locate this definition.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn with_span(self, name: impl Into<Arc<str>>) -> Self {
        let name = name.into();
        Self::new(move |env, mut context, finish| {
            let mut publish_context = match context.try_capture() {
                Ok(context) => context,
                Err(error) => return runtime::finish(finish, Exit::Die(Defect::from(error))),
            };
            let mut guard = match SpanGuard::start(Arc::clone(&env), &mut context.trace, &name) {
                Ok(guard) => guard,
                Err(error) => return runtime::finish(finish, Exit::Die(Defect::from(error))),
            };
            publish_context.trace.span.clone_from(&context.trace.span);
            self.clone().execute(
                env,
                context,
                runtime::continuation(move |outcome| {
                    let outcome = runtime::publish(outcome, &publish_context);
                    guard.settle(&outcome);
                    drop(guard);
                    runtime::finish(finish, outcome)
                }),
            )
        })
    }

    /// Reserve the span's terminal callback before starting instrumentation.
    pub fn with_span_with_storage(
        self,
        storage: &EffectConstruction<R, E>,
        name: impl Into<Arc<str>>,
    ) -> Self {
        let name = name.into();
        let bound = self.cleanup_bound();
        let on_capacity = storage.on_capacity;
        Self::new_in(storage, move |env, mut context, finish| {
            let prepare = || -> Result<_, MemoryError> {
                let frames = context.frames().ok_or(MemoryError::MissingRuntimeStorage)?;
                let after = frames.reserve()?;
                let resume = frames.reserve()?;
                Ok((
                    self.try_clone_recipe()?,
                    after,
                    resume,
                    context.try_capture()?,
                ))
            };
            let (program, after, resume, mut publish_context) = match prepare() {
                Ok(prepared) => prepared,
                Err(error) => {
                    return finish
                        .call(runtime::capacity_failure(on_capacity, error))
                        .unwrap_or(runtime::Step::Done);
                }
            };
            let mut guard = match SpanGuard::start(Arc::clone(&env), &mut context.trace, &name) {
                Ok(guard) => guard,
                Err(error) => {
                    return runtime::finish(finish, runtime::capacity_failure(on_capacity, error));
                }
            };
            publish_context.trace.span.clone_from(&context.trace.span);
            program.execute(
                env,
                context,
                Once::prepared(after, move |outcome| {
                    let outcome = runtime::publish(outcome, &publish_context);
                    guard.settle(&outcome);
                    drop(guard);
                    runtime::Step::More(Once::prepared(resume, move |()| {
                        finish.call(outcome).unwrap_or(runtime::Step::Done)
                    }))
                }),
            )
        })
        .with_cleanup_bound(bound)
    }
}

#[cfg(test)]
mod prepared_log_tests;

#[cfg(test)]
pub(crate) fn counted_test_allocations<T>(run: impl FnOnce() -> T) -> (T, usize) {
    prepared_log_tests::counted_allocations(run)
}
