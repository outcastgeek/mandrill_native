//! Tracing-backed logging and span adapters.
//!
//! [`TracingBackend`] uses a caller-supplied `tracing::Dispatch`, active-span
//! capacity, and `Diagnostics` service. Construct its logger and tracer, then
//! expose them through the application's `HasLogger` and `HasTracer`
//! capabilities. Effect carries span context through execution; this adapter
//! sends events to the selected dispatcher without installing a global
//! subscriber. Redaction runs before events reach the backend.
//!
//! At startup, provision span slots with [`TracingStorage::prepare`] and
//! pass the storage to [`TracingBackend::new`]. Use [`TracingBackend::prepare`]
//! when also provisioning bounded span names and annotations. Install the
//! logger and tracer in `R` after checking their construction results. The
//! host controls the subscriber and any exporters attached to it.

use effect::memory::{Bytes, FramePool, MemoryError, PreparedMemory, RegionId, SharedFrameValue};
use effect::{
    AdmissionPermit, Annotations, Defect, Diagnostics, Effect, EffectConstruction, HasClock,
    HasTracer, LogEvent, LogLevel, Logger, PollInstrumentation, PreparedAdmissionPermit,
    PreparedDiagnostics, PreparedLogEvent, PreparedPollHook, PreparedTraceAnnotations,
    PreparedTraceContext, PreparedTracePool, SpanFinish, SpanId, SpanStart, Tracer,
};
/// Hot-swappable per-runtime dispatch, exact `::`-boundary target filter, and bounded log sink.
mod filter;
/// Prepared native span records and checked metadata redaction backing.
mod prepared;
#[cfg(test)]
/// Allocation and poll-scope restoration tests for tracing storage adapters.
mod storage_tests;
pub use filter::{
    FilterLogSink, PreparedFilterLogSinkCapacity, PreparedFilterLogSinkDemand, SharedDispatch,
    SinkEventRecord, SinkFieldValue, SinkSpanRecord, SinkTraceContext, TargetFilter,
    TargetFilterError, clear_worker_dispatch, install_worker_dispatch,
};

/// Native `tracing` dispatch types accepted by [`TracingBackend`] and [`SharedDispatch`].
pub mod native {
    pub use tracing::Dispatch;
    pub use tracing::callsite::rebuild_interest_cache;
    pub use tracing::dispatcher::with_default;
}
pub use prepared::{
    PreparedSpanAnnotations, PreparedSpanStart, PreparedTracingCapacity, PreparedTracingDemand,
};
use prepared::{PreparedSpans, SpanOwner, capacity_defect};
use std::alloc::Layout;
use std::num::{NonZeroU64, NonZeroUsize};
use std::sync::Arc;
use tracing::{event, span};
/// Adapter that emits Effect telemetry through the `tracing` subscriber.
pub struct TracingBackend {
    /// Live native spans keyed by local Effect identity, never by `OTel` wire IDs.
    spans: SharedFrameValue<Spans>,
    /// Retained control backing used to admit instrumentation operations.
    controls: FramePool<'static>,
    /// Caller-owned dispatch; this backend never installs a global subscriber.
    dispatch: tracing::Dispatch,
    /// Explicit maximum live span ownership retained by this adapter.
    capacity: NonZeroUsize,
    /// Explicit native `tracing` level used when creating Effect spans.
    span_level: tracing::Level,
    /// Best-effort telemetry failures stay separate from business outcomes.
    diagnostics: Diagnostics,
    /// Preadmitted diagnostic storage used by the prepared tracing route.
    prepared_diagnostics: Option<PreparedDiagnostics>,
}
/// Selected ordinary or prepared storage for the backend’s live native span index.
enum Spans {
    /// Use the ordinary shared ownership or admission route.
    Ordinary(
        #[doc = "Native span record retained while this owner or poll loan remains live."]
        PreparedSpans,
    ),
    /// Use explicitly provisioned fixed storage and admission.
    Prepared(
        #[doc = "Native span record retained while this owner or poll loan remains live."]
        PreparedSpans,
    ),
}

/// Startup-owned regional span bank, independent of native subscriber construction.
pub struct TracingStorage {
    /// Retained span storage or admission count controlling live native spans.
    spans: SharedFrameValue<Spans>,
    /// Retained control backing used to admit instrumentation operations.
    controls: FramePool<'static>,
    /// Explicit capacity envelope controlling this record’s storage admission.
    capacity: NonZeroUsize,
}
impl TracingStorage {
    /// Construct the ordinary span-bank capacity corresponding to `TracingStorage::prepare`.
    const fn ordinary_capacity(capacity: NonZeroUsize) -> PreparedTracingCapacity {
        PreparedTracingCapacity {
            spans: capacity,
            name_bytes: Bytes::new(0),
            annotations: 0,
            annotation_bytes: Bytes::new(0),
        }
    }

    /// Exact control-frame layout reserved from `controls` for one `TracingStorage` / `TracingBackend`.
    #[must_use]
    pub const fn control_frame_layout() -> Layout {
        Layout::new::<Spans>()
    }

    /// Exact span-region payload bytes for `TracingStorage::prepare`, excluding allocator overhead.
    ///
    /// # Errors
    ///
    /// Returns a layout or arithmetic error if the selected capacity cannot be represented.
    pub fn storage_bytes(capacity: NonZeroUsize) -> Result<Bytes, MemoryError> {
        Self::ordinary_capacity(capacity).storage_bytes()
    }

    /// Exact fresh-partition capacity for `TracingStorage::prepare`, including region allocator
    /// headers and block rounding for every internal allocation.
    ///
    /// # Errors
    ///
    /// Returns a layout or arithmetic error if the selected capacity cannot be represented.
    pub fn partition_bytes(capacity: NonZeroUsize) -> Result<Bytes, MemoryError> {
        Self::ordinary_capacity(capacity).partition_bytes()
    }

    /// Complete regional demand (payload bytes, exact partition bytes, allocation count, and
    /// control-frame layout) for `TracingStorage::prepare`.
    ///
    /// # Errors
    ///
    /// Returns a layout or arithmetic error if the selected capacity cannot be represented.
    pub fn partition_demand(capacity: NonZeroUsize) -> Result<PreparedTracingDemand, MemoryError> {
        Self::ordinary_capacity(capacity).partition_demand()
    }

    ///
    /// # Errors
    ///
    /// Returns layout or arithmetic errors, or refusal from the selected region or frame pool while preparing span storage.
    pub fn prepare(
        controls: &FramePool<'static>,
        memory: &PreparedMemory<'static>,
        region: RegionId,
        capacity: NonZeroUsize,
    ) -> Result<Self, MemoryError> {
        Self::prepare_inner(
            controls,
            memory,
            region,
            Self::ordinary_capacity(capacity),
            false,
        )
    }
    /// Provision the backend’s selected span storage before constructing the tracing adapter.
    fn prepare_inner(
        controls: &FramePool<'static>,
        memory: &PreparedMemory<'static>,
        region: RegionId,
        capacity: PreparedTracingCapacity,
        prepared: bool,
    ) -> Result<Self, MemoryError> {
        let owner = controls.reserve()?;
        let spans = PreparedSpans::prepare(memory, region, capacity)?;
        Ok(Self {
            spans: owner.initialize_shared(if prepared {
                Spans::Prepared(spans)
            } else {
                Spans::Ordinary(spans)
            }),
            controls: controls.try_clone()?,
            capacity: capacity.spans,
        })
    }
    ///
    /// # Errors
    ///
    /// Returns an ownership retention error from the regional span record or control pool.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            spans: self.spans.try_clone()?,
            controls: self.controls.try_clone()?,
            capacity: self.capacity,
        })
    }
}

/// Provider admission retained through the tracked native span's destruction.
pub enum SpanAdmission {
    /// Admission from an ordinary provider.
    Ordinary(
        #[doc = "Admission permit retained until the corresponding native owner retires."]
        AdmissionPermit,
    ),
    /// Admission using startup-prepared provider controls.
    Prepared(
        #[doc = "Admission permit retained until the corresponding native owner retires."]
        PreparedAdmissionPermit,
    ),
}

/// Native tracing span paired with the admission permit retained until retirement.
struct LiveSpan {
    // Closing the last native span may submit its export synchronously. Keep
    // lifecycle admission until after that native destructor has returned.
    /// Native provider object or runtime handle retained by the adapter.
    native: tracing::Span,
    /// Span admission permit released when native span ownership retires.
    _retirement: Option<SpanAdmission>,
}

/// Span-start context staged for synchronous native span construction and redaction.
struct StartData<T> {
    /// Retained application value, metadata payload, or staged value range.
    value: T,
    /// Span admission permit released when native span ownership retires.
    retirement: Option<SpanAdmission>,
}

/// Retained ordinary or prepared native span borrowed for the duration of a poll.
enum SpanLoan {
    /// Use the ordinary shared ownership or admission route.
    Ordinary(
        #[doc = "Native span record retained while this owner or poll loan remains live."]
        SpanOwner,
    ),
    /// Use explicitly provisioned fixed storage and admission.
    Prepared(
        #[doc = "Native span record retained while this owner or poll loan remains live."]
        SpanOwner,
    ),
}

impl SpanLoan {
    /// Native runtime boundary exposed by the example application.
    fn native(&self) -> Option<&tracing::Span> {
        match self {
            Self::Ordinary(span) | Self::Prepared(span) => span.native(),
        }
    }
}

impl TracingBackend {
    /// Retain the selected dispatcher, span level, and bound the number of tracked spans.
    /// # Parameters
    /// - `dispatch` (`tracing::Dispatch`): The dispatch supplied to this operation.
    /// - `storage` (`&TracingStorage`): The caller-selected span storage and control pool.
    /// - `diagnostics` (`Diagnostics`): Separate sink for instrumentation or provider failures.
    /// - `span_level` (`tracing::Level`): Explicit native `tracing` level used when creating spans.
    ///
    /// # Returns
    /// Type: `Result<Self, MemoryError>`.
    ///
    /// # Errors
    ///
    /// Returns an ownership retention error when the supplied storage cannot be shared.
    pub fn new(
        dispatch: tracing::Dispatch,
        storage: &TracingStorage,
        diagnostics: Diagnostics,
        span_level: tracing::Level,
    ) -> Result<Self, MemoryError> {
        let retained = storage.try_clone()?;
        Ok(Self {
            spans: retained.spans,
            controls: retained.controls,
            capacity: retained.capacity,
            span_level,
            dispatch,
            diagnostics,
            prepared_diagnostics: None,
        })
    }

    /// Retain the same regional span controls with checked owner accounting.
    ///
    /// # Errors
    ///
    /// Returns an ownership retention error from the regional span record, control pool, or prepared diagnostics.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            spans: self.spans.try_clone()?,
            controls: self.controls.try_clone()?,
            dispatch: self.dispatch.clone(),
            capacity: self.capacity,
            span_level: self.span_level,
            diagnostics: self.diagnostics.clone(),
            prepared_diagnostics: self
                .prepared_diagnostics
                .as_ref()
                .map(PreparedDiagnostics::try_clone)
                .transpose()?,
        })
    }

    /// Install physical span records and metadata before the region is sealed.
    /// The caller's native subscriber retains its own independent lifecycle.
    ///
    /// # Errors
    ///
    /// Returns layout or arithmetic errors, or refusal from the selected region or frame pool while preparing and retaining span storage.
    pub fn prepare(
        dispatch: tracing::Dispatch,
        controls: &FramePool<'static>,
        memory: &PreparedMemory<'static>,
        region: RegionId,
        capacity: PreparedTracingCapacity,
        diagnostics: Diagnostics,
        span_level: tracing::Level,
    ) -> Result<Self, MemoryError> {
        let storage = TracingStorage::prepare_inner(controls, memory, region, capacity, true)?;
        Self::new(dispatch, &storage, diagnostics, span_level)
    }

    /// Read the explicit native `tracing` level configured for spans created by this backend.
    #[must_use]
    pub const fn span_level(&self) -> tracing::Level {
        self.span_level
    }

    /// Override the native `tracing` level used for spans created by this backend handle.
    #[must_use]
    pub const fn with_span_level(mut self, span_level: tracing::Level) -> Self {
        self.span_level = span_level;
        self
    }

    /// Select prepared diagnostics for best-effort instrumentation failures.
    #[must_use]
    pub fn with_prepared_diagnostics(mut self, diagnostics: PreparedDiagnostics) -> Self {
        self.prepared_diagnostics = Some(diagnostics);
        self
    }

    #[must_use]
    /// Count spans currently retained by this backend.
    /// # Returns
    /// Type: `usize`.
    pub fn active(&self) -> usize {
        match self.spans.value() {
            Spans::Ordinary(spans) | Spans::Prepared(spans) => spans.active(),
        }
    }

    /// Look up and retain a live native span without removing it from the backend index.
    fn find(&self, id: &str) -> Result<Option<SpanLoan>, MemoryError> {
        match self.spans.value() {
            Spans::Ordinary(spans) => spans.lookup(id).map(|owner| owner.map(SpanLoan::Ordinary)),
            Spans::Prepared(spans) => spans.lookup(id).map(|owner| owner.map(SpanLoan::Prepared)),
        }
    }

    /// Exact control-frame layout reserved from `controls` by [`TracingBackend::tracer`].
    ///
    /// Note that ordinary span creation also temporarily reserves `Layout::new::<Annotations>()`
    /// from `controls` while redacting annotations.
    #[must_use]
    pub const fn tracer_control_frame_layout<R>(_redact: &R) -> Layout
    where
        R: Fn(&Annotations) -> Result<Annotations, Defect> + Send + Sync + 'static,
    {
        layout_of_triple_with_two_builders::<R, _, _, _, _>(
            make_ordinary_tracer_start_no_hooks,
            make_tracer_finish_no_hook,
        )
    }

    /// Exact control-frame layout reserved from `controls` by [`TracingBackend::tracer_prepared`].
    ///
    /// Prepared span creation reserves zero additional control frames during execution.
    #[must_use]
    pub const fn tracer_prepared_control_frame_layout<R>(_redact: &R) -> Layout
    where
        R: Fn(&Annotations, &mut PreparedSpanAnnotations<'_>) -> Result<(), Defect>
            + Send
            + Sync
            + 'static,
    {
        layout_of_pair_from_builders(make_prepared_tracer_start::<R>, make_tracer_finish_no_hook)
    }

    /// Exact control-frame layout reserved from `controls` by [`TracingBackend::tracer_with_hooks`].
    ///
    /// Note that ordinary span creation also temporarily reserves `Layout::new::<Annotations>()`
    /// from `controls` while redacting annotations.
    #[must_use]
    pub const fn tracer_with_hooks_control_frame_layout<R, S, F>(
        _redact: &R,
        _start_native: &S,
        _finish_native: &F,
    ) -> Layout
    where
        R: Fn(&Annotations) -> Result<Annotations, Defect> + Send + Sync + 'static,
        S: Fn(&tracing::Span, &SpanStart) -> Result<(), Defect> + Send + Sync + 'static,
        F: Fn(&tracing::Span, &SpanFinish) -> Result<(), Defect> + Send + Sync + 'static,
    {
        layout_of_triple_with_two_builders::<R, _, _, _, _>(
            make_ordinary_hooks_start::<S>,
            make_tracer_finish_with_hook::<F>,
        )
    }

    /// Exact control-frame layout reserved from `controls` by [`TracingBackend::tracer_with_retained_hooks`].
    ///
    /// Note that ordinary span creation also temporarily reserves `Layout::new::<Annotations>()`
    /// from `controls` while redacting annotations.
    #[must_use]
    pub const fn tracer_with_retained_hooks_control_frame_layout<R, A, S, F>(
        _redact: &R,
        _admit: &A,
        _start_native: &S,
        _finish_native: &F,
    ) -> Layout
    where
        R: Fn(&Annotations) -> Result<Annotations, Defect> + Send + Sync + 'static,
        A: Fn() -> Result<SpanAdmission, Defect> + Send + Sync + 'static,
        S: Fn(&tracing::Span, &SpanStart) -> Result<(), Defect> + Send + Sync + 'static,
        F: Fn(&tracing::Span, &SpanFinish) -> Result<(), Defect> + Send + Sync + 'static,
    {
        layout_of_triple_with_two_builders::<R, _, _, _, _>(
            make_ordinary_retained_hooks_start::<A, S>,
            make_tracer_finish_with_hook::<F>,
        )
    }

    /// Exact control-frame layout reserved from `controls` by [`TracingBackend::tracer_with_prepared_hooks`].
    ///
    /// Prepared span creation reserves zero additional control frames during execution.
    #[must_use]
    pub const fn tracer_with_prepared_hooks_control_frame_layout<T, R, B, S, F>(
        _redact: &R,
        _before_start: &B,
        _start_native: &S,
        _finish_native: &F,
    ) -> Layout
    where
        R: Fn(&Annotations, &mut PreparedSpanAnnotations<'_>) -> Result<(), Defect>
            + Send
            + Sync
            + 'static,
        B: Fn(&PreparedSpanStart<'_>) -> Result<T, Defect> + Send + Sync + 'static,
        S: Fn(&tracing::Span, &PreparedSpanStart<'_>, T) -> Result<(), Defect>
            + Send
            + Sync
            + 'static,
        F: Fn(&tracing::Span, &SpanFinish) -> Result<(), Defect> + Send + Sync + 'static,
    {
        layout_of_pair_from_builders(
            make_prepared_hooks_start::<T, R, B, S>,
            make_tracer_finish_with_hook::<F>,
        )
    }

    /// Exact control-frame layout reserved from `controls` by [`TracingBackend::tracer_with_prepared_retained_hooks`].
    ///
    /// Prepared span creation reserves zero additional control frames during execution.
    #[must_use]
    pub const fn tracer_with_prepared_retained_hooks_control_frame_layout<T, R, B, S, F>(
        _redact: &R,
        _before_start: &B,
        _start_native: &S,
        _finish_native: &F,
    ) -> Layout
    where
        R: Fn(&Annotations, &mut PreparedSpanAnnotations<'_>) -> Result<(), Defect>
            + Send
            + Sync
            + 'static,
        B: Fn(&PreparedSpanStart<'_>) -> Result<(SpanAdmission, T), Defect> + Send + Sync + 'static,
        S: Fn(&tracing::Span, &PreparedSpanStart<'_>, T) -> Result<(), Defect>
            + Send
            + Sync
            + 'static,
        F: Fn(&tracing::Span, &SpanFinish) -> Result<(), Defect> + Send + Sync + 'static,
    {
        layout_of_pair_from_builders(
            make_prepared_retained_hooks_start::<T, R, B, S>,
            make_tracer_finish_with_hook::<F>,
        )
    }

    /// Exact control-frame layout reserved from `controls` by [`TracingBackend::logger`].
    ///
    /// Note that ordinary log emission also temporarily reserves `Layout::new::<Annotations>()`
    /// from `controls` while redacting annotations.
    #[must_use]
    pub const fn logger_control_frame_layout<R>(_redact: &R) -> Layout
    where
        R: Fn(&Annotations) -> Result<Annotations, Defect> + Send + Sync + 'static,
    {
        layout_of_pair_with_builder::<R, _, _>(make_ordinary_log_writer)
    }

    /// Exact control-frame layout reserved from `controls` by [`TracingBackend::logger_prepared`].
    ///
    /// Prepared log emission reserves zero additional control frames during execution.
    #[must_use]
    pub fn logger_prepared_control_frame_layout<R>(redact: &R) -> Layout
    where
        R: Fn(&PreparedTraceContext, &mut PreparedTraceAnnotations<'_>) -> Result<(), Defect>
            + Send
            + Sync
            + 'static,
    {
        let write = make_prepared_log_writer(None);
        Logger::prepared_layout(redact, &write)
    }

    /// Build an ordinary tracer that redacts annotations into `Annotations` before emitting spans.
    ///
    /// Prepared backends (constructed via [`TracingBackend::prepare`]) reject this ordinary
    /// heap-`Annotations` route with [`MemoryError::UnsupportedRunContract`]; use
    /// [`TracingBackend::tracer_prepared`] instead.
    ///
    /// # Errors
    ///
    /// Returns [`MemoryError::UnsupportedRunContract`] on prepared span storage, or a storage
    /// error if backend ownership, prepared diagnostics, or tracer callbacks cannot be admitted.
    pub fn tracer(
        &self,
        redact: impl Fn(&Annotations) -> Result<Annotations, Defect> + Send + Sync + 'static,
    ) -> Result<Tracer, MemoryError> {
        if !matches!(self.spans.value(), Spans::Ordinary(_)) {
            return Err(MemoryError::UnsupportedRunContract);
        }
        let start = self.try_clone()?;
        let finish = self.try_clone()?;
        let tracer = Tracer::new_with_storage(
            &self.controls,
            self.diagnostics.clone(),
            redact,
            make_ordinary_tracer_start_no_hooks(start),
            make_tracer_finish_no_hook(finish),
        )?;
        self.tracer_diagnostics(tracer)
    }

    /// Build a prepared tracer that redacts directly into preallocated regional span metadata
    /// with zero heap `Annotations`, zero `Arc<str>` cloning, and zero per-span control frames.
    ///
    /// # Errors
    ///
    /// Returns [`MemoryError::UnsupportedRunContract`] on ordinary span storage, or a storage
    /// error if backend ownership, prepared diagnostics, or tracer callbacks cannot be admitted.
    pub fn tracer_prepared(
        &self,
        redact: impl Fn(&Annotations, &mut PreparedSpanAnnotations<'_>) -> Result<(), Defect>
        + Send
        + Sync
        + 'static,
    ) -> Result<Tracer, MemoryError> {
        if !matches!(self.spans.value(), Spans::Prepared(_)) {
            return Err(MemoryError::UnsupportedRunContract);
        }
        let start = self.try_clone()?;
        let finish = self.try_clone()?;
        let tracer = Tracer::new_with_start_with_storage(
            &self.controls,
            self.diagnostics.clone(),
            make_prepared_tracer_start((start, redact)),
            make_tracer_finish_no_hook(finish),
        )?;
        self.tracer_diagnostics(tracer)
    }

    /// Decorate the same native spans used by ordinary `span!`.
    ///
    /// `start_native` runs before the span is entered or exposed, allowing a
    /// distributed parent to be attached before SDK span construction. The end
    /// callback observes the full Effect outcome before the last retained handle
    /// is released. Hook failures enter diagnostics through the core tracer.
    /// Neither callback may retain ambient guards across asynchronous work.
    ///
    /// Prepared backends reject this ordinary route with [`MemoryError::UnsupportedRunContract`];
    /// use [`TracingBackend::tracer_with_prepared_hooks`] instead.
    ///
    /// # Errors
    ///
    /// Returns [`MemoryError::UnsupportedRunContract`] on prepared span storage, or a storage
    /// error if backend ownership, prepared diagnostics, or tracer callbacks cannot be admitted.
    pub fn tracer_with_hooks(
        &self,
        redact: impl Fn(&Annotations) -> Result<Annotations, Defect> + Send + Sync + 'static,
        start_native: impl Fn(&tracing::Span, &SpanStart) -> Result<(), Defect> + Send + Sync + 'static,
        finish_native: impl Fn(&tracing::Span, &SpanFinish) -> Result<(), Defect>
        + Send
        + Sync
        + 'static,
    ) -> Result<Tracer, MemoryError> {
        if !matches!(self.spans.value(), Spans::Ordinary(_)) {
            return Err(MemoryError::UnsupportedRunContract);
        }
        let start = self.try_clone()?;
        let finish = self.try_clone()?;
        let tracer = Tracer::new_with_storage(
            &self.controls,
            self.diagnostics.clone(),
            redact,
            make_ordinary_hooks_start((start, start_native)),
            make_tracer_finish_with_hook((finish, finish_native)),
        )?;
        self.tracer_diagnostics(tracer)
    }

    /// Keep the admitted provider operation live through all tracked native
    /// span borrows, including the actual native close/export submission.
    ///
    /// Prepared backends reject this ordinary route with [`MemoryError::UnsupportedRunContract`];
    /// use [`TracingBackend::tracer_with_prepared_retained_hooks`] instead.
    ///
    /// # Errors
    ///
    /// Returns [`MemoryError::UnsupportedRunContract`] on prepared span storage, or a storage
    /// error if backend ownership, prepared diagnostics, or tracer callbacks cannot be admitted.
    pub fn tracer_with_retained_hooks(
        &self,
        redact: impl Fn(&Annotations) -> Result<Annotations, Defect> + Send + Sync + 'static,
        admit: impl Fn() -> Result<SpanAdmission, Defect> + Send + Sync + 'static,
        start_native: impl Fn(&tracing::Span, &SpanStart) -> Result<(), Defect> + Send + Sync + 'static,
        finish_native: impl Fn(&tracing::Span, &SpanFinish) -> Result<(), Defect>
        + Send
        + Sync
        + 'static,
    ) -> Result<Tracer, MemoryError> {
        if !matches!(self.spans.value(), Spans::Ordinary(_)) {
            return Err(MemoryError::UnsupportedRunContract);
        }
        let start = self.try_clone()?;
        let finish = self.try_clone()?;
        let tracer = Tracer::new_with_storage(
            &self.controls,
            self.diagnostics.clone(),
            redact,
            make_ordinary_retained_hooks_start((start, admit, start_native)),
            make_tracer_finish_with_hook((finish, finish_native)),
        )?;
        self.tracer_diagnostics(tracer)
    }

    /// Reserve actual span storage before redaction and separately stage any
    /// native integration data before constructing or decorating the span.
    /// The redactor writes to a fixed destination, and checked refusal skips
    /// all subscriber work. Integration captures remain the caller's domain.
    ///
    /// # Errors
    ///
    /// Returns [`MemoryError::UnsupportedRunContract`] on ordinary span storage, or a storage
    /// error if backend ownership, prepared diagnostics, or tracer callbacks cannot be admitted.
    pub fn tracer_with_prepared_hooks<T>(
        &self,
        redact: impl Fn(&Annotations, &mut PreparedSpanAnnotations<'_>) -> Result<(), Defect>
        + Send
        + Sync
        + 'static,
        before_start: impl Fn(&PreparedSpanStart<'_>) -> Result<T, Defect> + Send + Sync + 'static,
        start_native: impl Fn(&tracing::Span, &PreparedSpanStart<'_>, T) -> Result<(), Defect>
        + Send
        + Sync
        + 'static,
        finish_native: impl Fn(&tracing::Span, &SpanFinish) -> Result<(), Defect>
        + Send
        + Sync
        + 'static,
    ) -> Result<Tracer, MemoryError> {
        if !matches!(self.spans.value(), Spans::Prepared(_)) {
            return Err(MemoryError::UnsupportedRunContract);
        }
        let start = self.try_clone()?;
        let finish = self.try_clone()?;
        let tracer = Tracer::new_with_start_with_storage(
            &self.controls,
            self.diagnostics.clone(),
            make_prepared_hooks_start((start, redact, before_start, start_native)),
            make_tracer_finish_with_hook((finish, finish_native)),
        )?;
        self.tracer_diagnostics(tracer)
    }

    /// Retain the provider permit with the same physical record as the prepared
    /// native span. The staging value remains scoped to its start callback.
    ///
    /// # Errors
    ///
    /// Returns [`MemoryError::UnsupportedRunContract`] on ordinary span storage, or a storage
    /// error if backend ownership, prepared diagnostics, or tracer callbacks cannot be admitted.
    pub fn tracer_with_prepared_retained_hooks<T>(
        &self,
        redact: impl Fn(&Annotations, &mut PreparedSpanAnnotations<'_>) -> Result<(), Defect>
        + Send
        + Sync
        + 'static,
        before_start: impl Fn(&PreparedSpanStart<'_>) -> Result<(SpanAdmission, T), Defect>
        + Send
        + Sync
        + 'static,
        start_native: impl Fn(&tracing::Span, &PreparedSpanStart<'_>, T) -> Result<(), Defect>
        + Send
        + Sync
        + 'static,
        finish_native: impl Fn(&tracing::Span, &SpanFinish) -> Result<(), Defect>
        + Send
        + Sync
        + 'static,
    ) -> Result<Tracer, MemoryError> {
        if !matches!(self.spans.value(), Spans::Prepared(_)) {
            return Err(MemoryError::UnsupportedRunContract);
        }
        let start = self.try_clone()?;
        let finish = self.try_clone()?;
        let tracer = Tracer::new_with_start_with_storage(
            &self.controls,
            self.diagnostics.clone(),
            make_prepared_retained_hooks_start((start, redact, before_start, start_native)),
            make_tracer_finish_with_hook((finish, finish_native)),
        )?;
        self.tracer_diagnostics(tracer)
    }

    /// Attach the backend’s diagnostics sink to the constructed tracer.
    fn tracer_diagnostics(&self, tracer: Tracer) -> Result<Tracer, MemoryError> {
        match &self.prepared_diagnostics {
            Some(diagnostics) => Ok(tracer.with_prepared_diagnostics(diagnostics.try_clone()?)),
            None => Ok(tracer),
        }
    }

    /// Attach the backend’s diagnostics sink to the constructed logger.
    fn logger_diagnostics(&self, logger: Logger) -> Result<Logger, MemoryError> {
        match &self.prepared_diagnostics {
            Some(diagnostics) => Ok(logger.with_prepared_diagnostics(diagnostics.try_clone()?)),
            None => Ok(logger),
        }
    }

    /// Start a prepared native span directly from borrowed metadata without constructing
    /// an ordinary [`SpanStart`], `Arc<str>`, or heap [`Annotations`].
    ///
    /// # Errors
    ///
    /// Returns a typed defect preserving the underlying [`MemoryError`] if this backend was not
    /// prepared via [`TracingBackend::prepare`], if span capacity or metadata bounds are exceeded,
    /// if parent lookup fails, or if `redact` returns a defect.
    pub fn start_prepared_span(
        &self,
        name: &str,
        parent: Option<&str>,
        time: std::time::Duration,
        redact: impl FnOnce(&mut PreparedSpanAnnotations<'_>) -> Result<(), Defect>,
    ) -> Result<Option<SpanId>, Defect> {
        let Spans::Prepared(spans) = self.spans.value() else {
            return Err(capacity_defect(MemoryError::UnsupportedRunContract));
        };
        let mut vacancy = spans.reserve()?;
        vacancy.write_borrowed(name, redact)?;
        let info = vacancy
            .info_borrowed(name, None, time)
            .map_err(capacity_defect)?;
        let parent_loan = parent
            .map(|id| self.find(id))
            .transpose()
            .map_err(capacity_defect)?
            .flatten();
        let native = tracing::dispatcher::with_default(&self.dispatch, || {
            make_span_in_default(
                self.span_level,
                parent_loan.as_ref(),
                info.name,
                &info,
                info.time,
            )
        });
        let Some(native_id) = native.id().and_then(|id| NonZeroU64::new(id.into_u64())) else {
            return Ok(None);
        };
        let id = SpanId::from_u64(native_id.get());
        spans.insert(
            native_id,
            vacancy.publish(
                native_id,
                LiveSpan {
                    native,
                    _retirement: None,
                },
            ),
        )?;
        Ok(Some(id))
    }

    /// Start and retain one ordinary native span in regional [`TracingStorage`] with explicit
    /// admission and decoration hooks (used by [`effect_otel`] handle adapters).
    ///
    /// # Errors
    /// Returns a typed [`Defect`] preserving any underlying [`MemoryError`] if span capacity
    /// is exhausted, admission fails, or decoration returns a defect.
    pub fn start_retained_span(
        &self,
        info: &SpanStart,
        admit: impl Fn() -> Result<Option<SpanAdmission>, Defect>,
        decorate: impl Fn(&tracing::Span, &SpanStart) -> Result<(), Defect>,
    ) -> Result<Option<SpanId>, Defect> {
        match self.spans.value() {
            Spans::Ordinary(_) => self.start(info, &admit, &decorate),
            Spans::Prepared(_) => self.start_prepared(
                info,
                |_, _| Ok(()),
                |_, ()| {
                    Ok(StartData {
                        value: (),
                        retirement: admit()?,
                    })
                },
                |span, _, ()| decorate(span, info),
            ),
        }
    }

    /// Finish and retire a tracked native span while invoking a native finish decorator under
    /// this backend's selected dispatch.
    ///
    /// # Errors
    /// Returns a typed [`Defect`] preserving any underlying [`MemoryError`] or decorator failure.
    pub fn finish_retained_span(
        &self,
        info: &SpanFinish,
        decorate: impl Fn(&tracing::Span, &SpanFinish) -> Result<(), Defect>,
    ) -> Result<(), Defect> {
        self.finish(info, &decorate)
    }

    /// Finish and retire a tracked native span without invoking a native finish hook.
    ///
    /// # Errors
    ///
    /// Returns a typed defect preserving any underlying [`MemoryError`] from span index removal.
    pub fn finish_span(&self, info: &SpanFinish) -> Result<(), Defect> {
        self.finish_without_hook(info)
    }

    /// Borrow a live native span for one checked synchronous operation.
    ///
    /// The map lock is released before the callback. A missing/closed identity
    /// returns `None`; this does not construct a replacement span or reinterpret
    /// local Effect IDs as distributed identities. Adapter admission covers
    /// the native borrow. An explicit native clone that escapes the callback
    /// follows the caller's native lifecycle contract.
    ///
    /// # Errors
    ///
    /// Returns an ownership retention error if the matching span cannot be borrowed; the action is not invoked on refusal.
    pub fn with_native<T>(
        &self,
        id: &SpanId,
        action: impl FnOnce(&tracing::Span) -> T,
    ) -> Result<Option<T>, MemoryError> {
        self.with_native_text(id.as_str(), action)
    }

    /// Borrow a span by its checked textual identity, as carried by a prepared trace.
    ///
    /// # Errors
    ///
    /// Returns an ownership retention error if the matching span cannot be borrowed; the action is not invoked on refusal.
    pub fn with_native_text<T>(
        &self,
        id: &str,
        action: impl FnOnce(&tracing::Span) -> T,
    ) -> Result<Option<T>, MemoryError> {
        let Some(owner) = self.find(id)? else {
            return Ok(None);
        };
        let Some(span) = owner.native() else {
            return Ok(None);
        };
        Ok(Some(tracing::dispatcher::with_default(
            &self.dispatch,
            || action(span),
        )))
    }

    /// Borrow the selected dispatch for native subscriber composition.
    #[must_use]
    pub const fn dispatch(&self) -> &tracing::Dispatch {
        &self.dispatch
    }
    /// Build a level-filtered logger that redacts annotations before emission.
    /// # Parameters
    /// - `minimum` (`LogLevel`): Lower bound enforced by this policy.
    /// - `redact` (`impl Fn(&Annotations) -> Result<Annotations, Defect> + Send + Sync + 'static`): The redact supplied to this operation.
    ///
    /// # Returns
    /// Type: `Result<Logger, MemoryError>`.
    ///
    /// # Errors
    ///
    /// Returns a storage error if backend ownership, prepared diagnostics, or logger callbacks cannot be retained in the selected frame pool. Redaction and emission errors are reported later through diagnostics.
    pub fn logger(
        &self,
        minimum: LogLevel,
        redact: impl Fn(&Annotations) -> Result<Annotations, Defect> + Send + Sync + 'static,
    ) -> Result<Logger, MemoryError> {
        let backend = self.try_clone()?;
        let logger = Logger::new_with_storage(
            &self.controls,
            minimum,
            self.diagnostics.clone(),
            redact,
            make_ordinary_log_writer(backend),
        )?;
        self.logger_diagnostics(logger)
    }

    /// Build a level-filtered prepared logger backed by `pool` that redacts borrowed
    /// [`PreparedTraceContext`] annotations into preallocated regional snapshots before emission.
    ///
    /// # Errors
    ///
    /// Returns a storage error if backend ownership, prepared diagnostics, or the prepared
    /// logger backend cannot be admitted in the selected frame pool.
    pub fn logger_prepared(
        &self,
        minimum: LogLevel,
        pool: PreparedTracePool,
        redact: impl Fn(&PreparedTraceContext, &mut PreparedTraceAnnotations<'_>) -> Result<(), Defect>
        + Send
        + Sync
        + 'static,
    ) -> Result<Logger, MemoryError> {
        let backend = self.try_clone()?;
        let logger = Logger::new_prepared(
            &self.controls,
            minimum,
            self.diagnostics.clone(),
            pool,
            redact,
            make_prepared_log_writer(Some(backend)),
        )?;
        self.logger_diagnostics(logger)
    }

    /// Emit an ordinary redacted `LogEvent` under this backend's selected tracing dispatch.
    fn emit_ordinary_log_event(&self, event: &LogEvent) -> Result<(), Defect> {
        if !self.dispatch.enabled(log_event_metadata(event.level)) {
            return Ok(());
        }
        let parent = event
            .context
            .span
            .as_ref()
            .map(|id| self.find(id.as_str()))
            .transpose()
            .map_err(capacity_defect)?
            .flatten();
        let parent_id = parent
            .as_ref()
            .and_then(SpanLoan::native)
            .and_then(tracing::Span::id);
        let anns: &Annotations = &event.context.annotations;
        let projected = ProjectedLogMeta::from_ordinary(anns);
        let extra = OrdinaryAnnotationsDisplay(anns);
        let extra_val = extra.has_entries().then(|| tracing::field::display(&extra));
        emit_log_in_dispatch(
            &self.dispatch,
            event.level,
            parent_id,
            &projected,
            &event.message,
            extra_val.as_ref(),
        );
        Ok(())
    }

    /// Emit a prepared redacted `PreparedLogEvent` under this backend's selected tracing dispatch.
    fn emit_prepared_log_event(&self, event: &PreparedLogEvent<'_>) -> Result<(), Defect> {
        if !self.dispatch.enabled(log_event_metadata(event.level)) {
            return Ok(());
        }
        let parent = event
            .context
            .span()
            .map(|id| self.find(id))
            .transpose()
            .map_err(capacity_defect)?
            .flatten();
        let parent_id = parent
            .as_ref()
            .and_then(SpanLoan::native)
            .and_then(tracing::Span::id);
        let projected = ProjectedLogMeta::from_prepared(event.context);
        let extra = PreparedAnnotationsDisplay(event.context);
        let extra_val = extra.has_entries().then(|| tracing::field::display(&extra));
        emit_log_in_dispatch(
            &self.dispatch,
            event.level,
            parent_id,
            &projected,
            event.message,
            extra_val.as_ref(),
        );
        Ok(())
    }

    ///
    /// # Parameters
    /// - `info` (`&SpanStart`): The info supplied to this operation.
    ///
    /// # Returns
    /// Type: `Result<Option<SpanId>, Defect>`.
    fn start(
        &self,
        info: &SpanStart,
        admit: &impl Fn() -> Result<Option<SpanAdmission>, Defect>,
        decorate: &impl Fn(&tracing::Span, &SpanStart) -> Result<(), Defect>,
    ) -> Result<Option<SpanId>, Defect> {
        let Spans::Ordinary(spans) = self.spans.value() else {
            return Err(capacity_defect(MemoryError::UnsupportedRunContract));
        };
        let vacancy = spans.reserve()?;
        let retirement = admit()?;
        let parent = info
            .parent
            .as_ref()
            .map(|id| self.find(id.as_str()))
            .transpose()
            .map_err(capacity_defect)?
            .flatten();
        let native = tracing::dispatcher::with_default(&self.dispatch, || {
            let native = make_span_in_default(
                self.span_level,
                parent.as_ref(),
                &info.name,
                &info.annotations,
                info.time,
            );
            decorate(&native, info)?;
            Ok::<_, Defect>(native)
        })?;
        let Some(native_id) = native.id().and_then(|id| NonZeroU64::new(id.into_u64())) else {
            return Ok(None);
        };
        let id = SpanId::from_u64(native_id.get());
        spans.insert(
            native_id,
            vacancy.publish(
                native_id,
                LiveSpan {
                    native,
                    _retirement: retirement,
                },
            ),
        )?;
        Ok(Some(id))
    }

    /// Reserve and stage a span before constructing and publishing its native tracing span.
    fn start_prepared<T, D>(
        &self,
        info: &SpanStart,
        redact: impl FnOnce(&Annotations, &mut PreparedSpanAnnotations<'_>) -> Result<T, Defect>,
        before: impl FnOnce(&PreparedSpanStart<'_>, T) -> Result<StartData<D>, Defect>,
        decorate: impl FnOnce(&tracing::Span, &PreparedSpanStart<'_>, D) -> Result<(), Defect>,
    ) -> Result<Option<SpanId>, Defect> {
        let Spans::Prepared(spans) = self.spans.value() else {
            return Err(capacity_defect(MemoryError::UnsupportedRunContract));
        };
        let mut vacancy = spans.reserve()?;
        let redacted = vacancy.write(info, redact)?;
        let info = vacancy.info(info).map_err(capacity_defect)?;
        let StartData { value, retirement } = before(&info, redacted)?;
        let parent = info
            .parent
            .map(|id| self.find(id.as_str()))
            .transpose()
            .map_err(capacity_defect)?
            .flatten();
        let native = tracing::dispatcher::with_default(&self.dispatch, || {
            let native = make_span_in_default(
                self.span_level,
                parent.as_ref(),
                info.name,
                &info,
                info.time,
            );
            decorate(&native, &info, value)?;
            Ok::<_, Defect>(native)
        })?;
        let Some(native_id) = native.id().and_then(|id| NonZeroU64::new(id.into_u64())) else {
            return Ok(None);
        };
        let id = SpanId::from_u64(native_id.get());
        spans.insert(
            native_id,
            vacancy.publish(
                native_id,
                LiveSpan {
                    native,
                    _retirement: retirement,
                },
            ),
        )?;
        Ok(Some(id))
    }

    /// Remove and record a finished native span without invoking a native finish hook.
    fn finish_without_hook(&self, info: &SpanFinish) -> Result<(), Defect> {
        let owner = match self.spans.value() {
            Spans::Ordinary(spans) => spans
                .remove(&info.id)
                .map_err(capacity_defect)?
                .map(SpanLoan::Ordinary),
            Spans::Prepared(spans) => spans
                .remove(&info.id)
                .map_err(capacity_defect)?
                .map(SpanLoan::Prepared),
        };
        if let Some(span) = owner.as_ref().and_then(SpanLoan::native) {
            record_finish(span, info);
        }
        Ok(())
    }

    ///
    /// # Parameters
    /// - `info` (`&SpanFinish`): The info supplied to this operation.
    ///
    /// # Returns
    /// Type: `Result<(), Defect>`.
    fn finish(
        &self,
        info: &SpanFinish,
        decorate: &impl Fn(&tracing::Span, &SpanFinish) -> Result<(), Defect>,
    ) -> Result<(), Defect> {
        let owner = match self.spans.value() {
            Spans::Ordinary(spans) => spans
                .remove(&info.id)
                .map_err(capacity_defect)?
                .map(SpanLoan::Ordinary),
            Spans::Prepared(spans) => spans
                .remove(&info.id)
                .map_err(capacity_defect)?
                .map(SpanLoan::Prepared),
        };
        if let Some(span) = owner.as_ref().and_then(SpanLoan::native) {
            record_finish(span, info);
            tracing::dispatcher::with_default(&self.dispatch, || decorate(span, info))?;
        }
        Ok(())
    }
}

/// Exact layout of `(A, BOut)` where `BOut` is the concrete return type of a closure builder.
const fn layout_of_pair_with_builder<A, BArg, BOut>(_builder: fn(BArg) -> BOut) -> Layout {
    Layout::new::<(A, BOut)>()
}

/// Exact layout of `(AOut, BOut)` from two concrete closure builders.
const fn layout_of_pair_from_builders<AArg, AOut, BArg, BOut>(
    _first: fn(AArg) -> AOut,
    _second: fn(BArg) -> BOut,
) -> Layout {
    Layout::new::<(AOut, BOut)>()
}

/// Exact layout of `(A, BOut, COut)` from one caller callback and two concrete closure builders.
const fn layout_of_triple_with_two_builders<A, BArg, BOut, CArg, COut>(
    _second: fn(BArg) -> BOut,
    _third: fn(CArg) -> COut,
) -> Layout {
    Layout::new::<(A, BOut, COut)>()
}

/// Concrete ordinary log writer closure shared by `TracingBackend::logger` and its layout query.
fn make_ordinary_log_writer(
    backend: TracingBackend,
) -> impl Fn(&LogEvent) -> Result<(), Defect> + Send + Sync + 'static {
    move |event| backend.emit_ordinary_log_event(event)
}

/// Concrete prepared log writer closure shared by `TracingBackend::logger_prepared` and its layout query.
fn make_prepared_log_writer(
    backend: Option<TracingBackend>,
) -> impl Fn(&PreparedLogEvent<'_>) -> Result<(), Defect> + Send + Sync + 'static {
    move |event| {
        let Some(backend) = backend.as_ref() else {
            return Err(capacity_defect(MemoryError::UnsupportedRunContract));
        };
        backend.emit_prepared_log_event(event)
    }
}

/// Concrete ordinary no-hook start closure shared by `TracingBackend::tracer` and its layout query.
fn make_ordinary_tracer_start_no_hooks(
    start: TracingBackend,
) -> impl Fn(&SpanStart) -> Result<Option<SpanId>, Defect> + Send + Sync + 'static {
    move |info| start.start(info, &|| Ok(None), &|_, _| Ok(()))
}

/// Concrete prepared no-hook start closure shared by `TracingBackend::tracer_prepared` and its layout query.
fn make_prepared_tracer_start<R>(
    (start, redact): (TracingBackend, R),
) -> impl Fn(&SpanStart) -> Result<Option<SpanId>, Defect> + Send + Sync + 'static
where
    R: Fn(&Annotations, &mut PreparedSpanAnnotations<'_>) -> Result<(), Defect>
        + Send
        + Sync
        + 'static,
{
    move |info| {
        start.start_prepared(
            info,
            &redact,
            |_, ()| {
                Ok(StartData {
                    value: (),
                    retirement: None,
                })
            },
            |_, _, ()| Ok(()),
        )
    }
}

/// Concrete ordinary hooked start closure shared by `TracingBackend::tracer_with_hooks` and its layout query.
fn make_ordinary_hooks_start<S>(
    (start, start_native): (TracingBackend, S),
) -> impl Fn(&SpanStart) -> Result<Option<SpanId>, Defect> + Send + Sync + 'static
where
    S: Fn(&tracing::Span, &SpanStart) -> Result<(), Defect> + Send + Sync + 'static,
{
    move |info| start.start(info, &|| Ok(None), &start_native)
}

/// Concrete ordinary retained-hook start closure shared by `TracingBackend::tracer_with_retained_hooks` and its layout query.
fn make_ordinary_retained_hooks_start<A, S>(
    (start, admit, start_native): (TracingBackend, A, S),
) -> impl Fn(&SpanStart) -> Result<Option<SpanId>, Defect> + Send + Sync + 'static
where
    A: Fn() -> Result<SpanAdmission, Defect> + Send + Sync + 'static,
    S: Fn(&tracing::Span, &SpanStart) -> Result<(), Defect> + Send + Sync + 'static,
{
    move |info| start.start(info, &|| admit().map(Some), &start_native)
}

/// Concrete prepared hooked start closure shared by `TracingBackend::tracer_with_prepared_hooks` and its layout query.
fn make_prepared_hooks_start<T, R, B, S>(
    (start, redact, before_start, start_native): (TracingBackend, R, B, S),
) -> impl Fn(&SpanStart) -> Result<Option<SpanId>, Defect> + Send + Sync + 'static
where
    R: Fn(&Annotations, &mut PreparedSpanAnnotations<'_>) -> Result<(), Defect>
        + Send
        + Sync
        + 'static,
    B: Fn(&PreparedSpanStart<'_>) -> Result<T, Defect> + Send + Sync + 'static,
    S: Fn(&tracing::Span, &PreparedSpanStart<'_>, T) -> Result<(), Defect> + Send + Sync + 'static,
{
    move |info| {
        start.start_prepared(
            info,
            &redact,
            |prepared, ()| {
                Ok(StartData {
                    value: before_start(prepared)?,
                    retirement: None,
                })
            },
            &start_native,
        )
    }
}

/// Concrete prepared retained-hook start closure shared by `TracingBackend::tracer_with_prepared_retained_hooks` and its layout query.
fn make_prepared_retained_hooks_start<T, R, B, S>(
    (start, redact, before_start, start_native): (TracingBackend, R, B, S),
) -> impl Fn(&SpanStart) -> Result<Option<SpanId>, Defect> + Send + Sync + 'static
where
    R: Fn(&Annotations, &mut PreparedSpanAnnotations<'_>) -> Result<(), Defect>
        + Send
        + Sync
        + 'static,
    B: Fn(&PreparedSpanStart<'_>) -> Result<(SpanAdmission, T), Defect> + Send + Sync + 'static,
    S: Fn(&tracing::Span, &PreparedSpanStart<'_>, T) -> Result<(), Defect> + Send + Sync + 'static,
{
    move |info| {
        start.start_prepared(
            info,
            &redact,
            |prepared, ()| {
                let (permit, value) = before_start(prepared)?;
                Ok(StartData {
                    value,
                    retirement: Some(permit),
                })
            },
            &start_native,
        )
    }
}

/// Concrete no-hook finish closure shared by plain tracers and their layout queries.
fn make_tracer_finish_no_hook(
    finish: TracingBackend,
) -> impl Fn(&SpanFinish) -> Result<(), Defect> + Send + Sync + 'static {
    move |info| finish.finish_without_hook(info)
}

/// Concrete hooked finish closure shared by hooked tracers and their layout queries.
fn make_tracer_finish_with_hook<F>(
    (finish, finish_native): (TracingBackend, F),
) -> impl Fn(&SpanFinish) -> Result<(), Defect> + Send + Sync + 'static
where
    F: Fn(&tracing::Span, &SpanFinish) -> Result<(), Defect> + Send + Sync + 'static,
{
    move |info| finish.finish(info, &finish_native)
}

/// Projected `effect.*` envelope metadata extracted from redacted log annotations.
struct ProjectedLogMeta<'a> {
    target: &'a str,
    trace_id: Option<&'a str>,
    span_id: Option<&'a str>,
    parent_span_id: Option<&'a str>,
    kind: Option<&'a str>,
    event: Option<&'a str>,
}

impl<'a> ProjectedLogMeta<'a> {
    fn from_ordinary(anns: &'a Annotations) -> Self {
        let get = |k: &str| {
            anns.get(k)
                .map(Arc::as_ref)
                .filter(|v: &&str| !v.is_empty())
        };
        Self {
            target: get("effect.target").unwrap_or(module_path!()),
            trace_id: get("effect.trace_id"),
            span_id: get("effect.span_id"),
            parent_span_id: get("effect.parent_span_id"),
            kind: get("effect.kind"),
            event: get("effect.event"),
        }
    }

    fn from_prepared(ctx: &'a PreparedTraceContext) -> Self {
        let get = |k: &str| ctx.get(k).filter(|v| !v.is_empty());
        Self {
            target: get("effect.target").unwrap_or(module_path!()),
            trace_id: get("effect.trace_id"),
            span_id: get("effect.span_id"),
            parent_span_id: get("effect.parent_span_id"),
            kind: get("effect.kind"),
            event: get("effect.event"),
        }
    }
}

/// Return whether `key` is promoted into a dedicated `effect.*` tracing event field.
fn is_projected_log_key(key: &str) -> bool {
    matches!(
        key,
        "effect.target"
            | "effect.trace_id"
            | "effect.span_id"
            | "effect.parent_span_id"
            | "effect.kind"
            | "effect.event"
    )
}

/// Format redacted `(key, value)` annotation pairs as zero-allocation structured `k=v` text.
fn fmt_structured_annotation_pairs<'a>(
    f: &mut std::fmt::Formatter<'_>,
    pairs: impl Iterator<Item = (&'a str, &'a str)>,
) -> std::fmt::Result {
    let mut first = true;
    for (key, value) in pairs {
        if key.is_empty() || is_projected_log_key(key) {
            continue;
        }
        if first {
            first = false;
        } else {
            f.write_str(" ")?;
        }
        for ch in key.chars() {
            if ch.is_ascii_whitespace() || ch == '=' {
                f.write_str("_")?;
            } else {
                std::fmt::Write::write_char(f, ch)?;
            }
        }
        f.write_str("=")?;
        let needs_quotes = value.is_empty()
            || value
                .bytes()
                .any(|b| b <= b' ' || b == b'=' || b == b'"' || b == b'\\');
        if needs_quotes {
            f.write_str("\"")?;
            for ch in value.chars() {
                match ch {
                    '"' => f.write_str("\\\"")?,
                    '\\' => f.write_str("\\\\")?,
                    '\n' => f.write_str("\\n")?,
                    '\r' => f.write_str("\\r")?,
                    '\t' => f.write_str("\\t")?,
                    other => std::fmt::Write::write_char(f, other)?,
                }
            }
            f.write_str("\"")?;
        } else {
            f.write_str(value)?;
        }
    }
    Ok(())
}

/// Zero-allocation structured formatter over redacted ordinary [`Annotations`].
struct OrdinaryAnnotationsDisplay<'a>(&'a Annotations);

impl OrdinaryAnnotationsDisplay<'_> {
    fn has_entries(&self) -> bool {
        self.0
            .keys()
            .any(|k| !k.is_empty() && !is_projected_log_key(k.as_ref()))
    }
}

impl std::fmt::Display for OrdinaryAnnotationsDisplay<'_> {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        fmt_structured_annotation_pairs(
            f,
            self.0.iter().map(|(k, v)| (k.as_ref(), v.as_ref())),
        )
    }
}

/// Zero-allocation structured formatter over redacted [`PreparedTraceContext`] annotations.
struct PreparedAnnotationsDisplay<'a>(&'a PreparedTraceContext);

impl PreparedAnnotationsDisplay<'_> {
    fn has_entries(&self) -> bool {
        self.0
            .annotations()
            .any(|(k, _)| !k.is_empty() && !is_projected_log_key(k))
    }
}

impl std::fmt::Display for PreparedAnnotationsDisplay<'_> {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        fmt_structured_annotation_pairs(f, self.0.annotations())
    }
}

/// Emit one static-callsite `"effect::log"` tracing event at the given compile-time level.
macro_rules! emit_effect_log_event {
    ($level:expr, $parent:expr, $meta:expr, $message:expr, $annotations:expr) => {
        event!(
            target: "effect::log",
            parent: $parent,
            $level,
            effect.target = $meta.target,
            effect.trace_id = $meta.trace_id,
            effect.span_id = $meta.span_id,
            effect.parent_span_id = $meta.parent_span_id,
            effect.kind = $meta.kind,
            effect.event = $meta.event,
            message = %$message,
            effect.annotations = $annotations,
        )
    };
}

fn emit_log_debug<D: std::fmt::Display>(
    parent_id: Option<tracing::span::Id>,
    meta: &ProjectedLogMeta<'_>,
    message: &str,
    annotations: Option<&tracing::field::DisplayValue<D>>,
) {
    emit_effect_log_event!(tracing::Level::DEBUG, parent_id, meta, message, annotations);
}

fn emit_log_info<D: std::fmt::Display>(
    parent_id: Option<tracing::span::Id>,
    meta: &ProjectedLogMeta<'_>,
    message: &str,
    annotations: Option<&tracing::field::DisplayValue<D>>,
) {
    emit_effect_log_event!(tracing::Level::INFO, parent_id, meta, message, annotations);
}

fn emit_log_warn<D: std::fmt::Display>(
    parent_id: Option<tracing::span::Id>,
    meta: &ProjectedLogMeta<'_>,
    message: &str,
    annotations: Option<&tracing::field::DisplayValue<D>>,
) {
    emit_effect_log_event!(tracing::Level::WARN, parent_id, meta, message, annotations);
}

fn emit_log_error<D: std::fmt::Display>(
    parent_id: Option<tracing::span::Id>,
    meta: &ProjectedLogMeta<'_>,
    message: &str,
    annotations: Option<&tracing::field::DisplayValue<D>>,
) {
    emit_effect_log_event!(tracing::Level::ERROR, parent_id, meta, message, annotations);
}

/// Emit one structured tracing event under `dispatch` with explicit parent linkage and
/// projected `effect.target` + structured redacted annotations.
fn emit_log_in_dispatch<D: std::fmt::Display>(
    dispatch: &tracing::Dispatch,
    level: LogLevel,
    parent_id: Option<tracing::span::Id>,
    meta: &ProjectedLogMeta<'_>,
    message: &str,
    annotations: Option<&tracing::field::DisplayValue<D>>,
) {
    tracing::dispatcher::with_default(dispatch, || match level {
        LogLevel::Debug => emit_log_debug(parent_id, meta, message, annotations),
        LogLevel::Info => emit_log_info(parent_id, meta, message, annotations),
        LogLevel::Warn => emit_log_warn(parent_id, meta, message, annotations),
        LogLevel::Error => emit_log_error(parent_id, meta, message, annotations),
    });
}

/// Return static event metadata for early `Dispatch::enabled` filtering before span lookup.
fn log_event_metadata(level: LogLevel) -> &'static tracing::Metadata<'static> {
    use tracing::callsite::{Callsite, Identifier};
    use tracing::field::FieldSet;
    use tracing::metadata::Kind;
    use tracing::subscriber::Interest;

    /// Zero-cost static callsite anchor for log-level enablement checks.
    struct StaticLogCallsite(&'static tracing::Metadata<'static>);
    impl Callsite for StaticLogCallsite {
        /// Ignore interest notifications; callers query `Dispatch::enabled` directly.
        fn set_interest(&self, _: Interest) {}
        /// Borrow the static metadata descriptor for this log level.
        fn metadata(&self) -> &tracing::Metadata<'_> {
            self.0
        }
    }

    const FIELDS: &[&str] = &[
        "effect.target",
        "effect.trace_id",
        "effect.span_id",
        "effect.parent_span_id",
        "effect.kind",
        "effect.event",
        "message",
        "effect.annotations",
    ];
    static DEBUG_SITE: StaticLogCallsite = StaticLogCallsite(&DEBUG_META);
    static DEBUG_META: tracing::Metadata<'static> = tracing::Metadata::new(
        "effect_log_debug",
        "effect::log",
        tracing::Level::DEBUG,
        None,
        None,
        Some(module_path!()),
        FieldSet::new(FIELDS, Identifier(&DEBUG_SITE)),
        Kind::EVENT,
    );
    static INFO_SITE: StaticLogCallsite = StaticLogCallsite(&INFO_META);
    static INFO_META: tracing::Metadata<'static> = tracing::Metadata::new(
        "effect_log_info",
        "effect::log",
        tracing::Level::INFO,
        None,
        None,
        Some(module_path!()),
        FieldSet::new(FIELDS, Identifier(&INFO_SITE)),
        Kind::EVENT,
    );
    static WARN_SITE: StaticLogCallsite = StaticLogCallsite(&WARN_META);
    static WARN_META: tracing::Metadata<'static> = tracing::Metadata::new(
        "effect_log_warn",
        "effect::log",
        tracing::Level::WARN,
        None,
        None,
        Some(module_path!()),
        FieldSet::new(FIELDS, Identifier(&WARN_SITE)),
        Kind::EVENT,
    );
    static ERROR_SITE: StaticLogCallsite = StaticLogCallsite(&ERROR_META);
    static ERROR_META: tracing::Metadata<'static> = tracing::Metadata::new(
        "effect_log_error",
        "effect::log",
        tracing::Level::ERROR,
        None,
        None,
        Some(module_path!()),
        FieldSet::new(FIELDS, Identifier(&ERROR_SITE)),
        Kind::EVENT,
    );

    match level {
        LogLevel::Debug => &DEBUG_META,
        LogLevel::Info => &INFO_META,
        LogLevel::Warn => &WARN_META,
        LogLevel::Error => &ERROR_META,
    }
}

/// Emit a static-callsite native tracing span at the given compile-time level.
macro_rules! make_effect_span {
    ($level:expr, $parent:expr, $name:expr, $annotations:expr, $time:expr) => {
        span!(
            parent: $parent,
            $level,
            stringify!(EffectSpan),
            name = %$name,
            annotations = ?$annotations,
            started = ?$time,
            outcome = tracing::field::Empty,
            cleanup_failed = tracing::field::Empty,
            finished = tracing::field::Empty,
            otel.name = tracing::field::Empty,
            otel.kind = tracing::field::Empty
        )
    };
}

/// Construct the native tracing span under the currently active default dispatch.
fn make_span_in_default(
    level: tracing::Level,
    parent: Option<&SpanLoan>,
    name: &str,
    annotations: &dyn std::fmt::Debug,
    time: std::time::Duration,
) -> tracing::Span {
    let parent = parent
        .and_then(SpanLoan::native)
        .and_then(tracing::Span::id);
    match level {
        tracing::Level::TRACE => {
            make_effect_span!(tracing::Level::TRACE, parent, name, annotations, time)
        }
        tracing::Level::DEBUG => {
            make_effect_span!(tracing::Level::DEBUG, parent, name, annotations, time)
        }
        tracing::Level::INFO => {
            make_effect_span!(tracing::Level::INFO, parent, name, annotations, time)
        }
        tracing::Level::WARN => {
            make_effect_span!(tracing::Level::WARN, parent, name, annotations, time)
        }
        tracing::Level::ERROR => {
            make_effect_span!(tracing::Level::ERROR, parent, name, annotations, time)
        }
    }
}

/// Record standard Effect span completion fields on the retained native span.
fn record_finish(span: &tracing::Span, info: &SpanFinish) {
    span.record(stringify!(outcome), tracing::field::debug(info.outcome));
    span.record(stringify!(cleanup_failed), info.cleanup_failed);
    span.record(stringify!(finished), tracing::field::debug(info.time));
}

/// Run a typed program inside a named span and its selected native poll instrumentation.
///
/// The environment supplies the tracer and clock. The instrumentation is selected
/// lazily from that same environment and applies to span start, body and finish.
/// Each native poll guard restores its caller's context on completion or unwind.
pub fn with_span<A, E, R>(
    name: impl Into<Arc<str>>,
    program: Effect<A, E, R>,
    select: impl Fn(&R) -> Arc<dyn PollInstrumentation> + Send + Sync + 'static,
) -> Effect<A, E, R>
where
    A: Send + 'static,
    E: Send + 'static,
    R: HasTracer + HasClock + Send + Sync + 'static,
{
    effect::effect! {
        poll_instrumentation;
        program: effect::span! { name: name, effect: program, },
        select: select,
    }
}

/// Run a typed program inside a named span and a caller-funded prepared poll hook.
///
/// Recipe construction and per-run hook installation draw exclusively from `storage`
/// without allocating global-heap `Effect` or `Arc<dyn PollInstrumentation>` owners.
/// The environment supplies the tracer and clock, and `select` lazily retains a concrete
/// [`PreparedPollHook`] (for example, [`TracingBackend::try_clone`]) from `R`.
pub fn with_span_in<A, E, R, H>(
    storage: &EffectConstruction<R, E>,
    name: impl Into<Arc<str>>,
    program: Effect<A, E, R>,
    select: impl Fn(&R) -> Result<H, MemoryError> + Send + Sync + 'static,
) -> Effect<A, E, R>
where
    A: Send + 'static,
    E: Send + 'static,
    R: HasTracer + HasClock + Send + Sync + 'static,
    H: PreparedPollHook,
{
    effect::span! {
        storage: storage,
        name: name,
        effect: program,
    }
    .with_prepared_poll_instrumentation(storage, select)
}

/// Thread-local native guards retained only for the duration of one poll.
#[doc(hidden)]
pub struct NativePollScope {
    // Leave the span before releasing its real owner or restoring the dispatcher.
    /// Whether this guard entered the retained native span and must exit it on drop.
    entered: bool,
    /// Retained owner keeping the native resource alive through current use.
    owner: Option<SpanLoan>,
    /// Selected tracing dispatch retained while native telemetry is emitted.
    _dispatch: tracing::dispatcher::DefaultGuard,
}

impl Drop for NativePollScope {
    /// Exit any entered native span before releasing its retained owner and restoring dispatch.
    fn drop(&mut self) {
        if self.entered {
            self.entered = false;
            if let Some(span) = self.owner.as_ref().and_then(SpanLoan::native) {
                let _ = span.with_subscriber(|(id, dispatch)| dispatch.exit(id));
            }
        }
    }
}

impl effect::PollScope for NativePollScope {}

impl NativePollScope {
    /// Inspect this guard's retained span after releasing the registry lock.
    /// The real span owner and its retirement permit outlive the callback.
    #[doc(hidden)]
    pub fn with_native<T>(&self, action: impl FnOnce(&tracing::Span) -> T) -> Option<T> {
        self.owner.as_ref().and_then(SpanLoan::native).map(action)
    }
}

impl TracingBackend {
    /// Enter this run's native span and retain the concrete per-poll guard.
    #[doc(hidden)]
    pub fn enter_poll_scope(
        &self,
        trace: &effect::TraceContext,
    ) -> Result<NativePollScope, MemoryError> {
        self.enter_native(trace.span.as_ref().map(SpanId::as_str))
    }

    /// Retain and enter the selected native span under the backend’s tracing dispatch.
    fn enter_native(&self, id: Option<&str>) -> Result<NativePollScope, MemoryError> {
        // Lookup completes and releases the registry lock before subscriber entry.
        let owner = id.map(|id| self.find(id)).transpose()?.flatten();
        let dispatch = tracing::dispatcher::set_default(&self.dispatch);
        let entered = owner
            .as_ref()
            .and_then(SpanLoan::native)
            .is_some_and(|span| {
                span.with_subscriber(|(id, dispatch)| dispatch.enter(id))
                    .is_some()
            });
        Ok(NativePollScope {
            entered,
            owner,
            _dispatch: dispatch,
        })
    }
}

impl effect::PollInstrumentation for TracingBackend {
    /// Enter the selected dispatch and this execution's native span on this thread.
    fn with_scope(
        &self,
        trace: &effect::TraceContext,
        poll: &mut dyn FnMut(),
    ) -> Result<(), Defect> {
        let _guard = self.enter_poll_scope(trace).map_err(Defect::from)?;
        poll();
        Ok(())
    }
}

impl PreparedPollHook for TracingBackend {
    /// Scope guard restoring the previously entered native context when dropped.
    type Guard<'a> = NativePollScope;
    /// Enter this adapter’s selected native context and return its restoration guard.
    fn enter<'a>(
        &'a self,
        trace: Option<&'a PreparedTraceContext>,
    ) -> Result<Self::Guard<'a>, Defect> {
        self.enter_native(trace.and_then(PreparedTraceContext::span))
            .map_err(Defect::from)
    }
    /// Enter the ordinary Effect trace context and return the guard that restores its native scope.
    fn enter_ordinary<'a>(
        &'a self,
        trace: &'a effect::TraceContext,
    ) -> Result<Self::Guard<'a>, Defect> {
        self.enter_poll_scope(trace).map_err(Defect::from)
    }
}
