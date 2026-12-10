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
    AdmissionPermit, Annotations, Defect, Diagnostics, Effect, HasClock, HasTracer, LogLevel,
    Logger, PollInstrumentation, PreparedAdmissionPermit, PreparedDiagnostics, PreparedPollHook,
    PreparedTraceContext, SharedAnnotations, SpanFinish, SpanId, SpanStart, Tracer,
};
/// Prepared native span records and checked metadata redaction backing.
mod prepared;
#[cfg(test)]
/// Allocation and poll-scope restoration tests for tracing storage adapters.
mod storage_tests;
pub use prepared::{PreparedSpanAnnotations, PreparedSpanStart, PreparedTracingCapacity};
use prepared::{PreparedSpans, SpanOwner, capacity_defect};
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
            PreparedTracingCapacity {
                spans: capacity,
                name_bytes: Bytes::new(0),
                annotations: 0,
                annotation_bytes: Bytes::new(0),
            },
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
    /// Retain the selected dispatcher and bound the number of tracked spans.
    /// # Parameters
    /// - `dispatch` (`tracing::Dispatch`): The dispatch supplied to this operation.
    /// - `storage` (`&TracingStorage`): The caller-selected span storage and control pool.
    /// - `diagnostics` (`Diagnostics`): Separate sink for instrumentation or provider failures.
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
    ) -> Result<Self, MemoryError> {
        let retained = storage.try_clone()?;
        Ok(Self {
            spans: retained.spans,
            controls: retained.controls,
            capacity: retained.capacity,
            dispatch,
            diagnostics,
            prepared_diagnostics: None,
        })
    }

    /// Retain the same regional span controls with checked owner accounting.
    ///
    /// # Errors
    ///
    /// Returns an ownership retention error from the regional span record or control pool.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            spans: self.spans.try_clone()?,
            controls: self.controls.try_clone()?,
            dispatch: self.dispatch.clone(),
            capacity: self.capacity,
            diagnostics: self.diagnostics.clone(),
            prepared_diagnostics: self.prepared_diagnostics.clone(),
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
    ) -> Result<Self, MemoryError> {
        let storage = TracingStorage::prepare_inner(controls, memory, region, capacity, true)?;
        Self::new(dispatch, &storage, diagnostics)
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

    /// Build a tracer that redacts annotations before emitting spans.
    /// # Parameters
    /// - `redact` (`impl Fn(&Annotations) -> Result<Annotations, Defect> + Send + Sync + 'static`): The redact supplied to this operation.
    ///
    /// # Returns
    /// Type: `Result<Tracer, MemoryError>`.
    ///
    /// # Errors
    ///
    /// Returns a storage error if backend ownership cannot be retained or the selected frame pool cannot hold the tracer callbacks. Redaction and hook errors are reported later through diagnostics.
    pub fn tracer(
        &self,
        redact: impl Fn(&Annotations) -> Result<Annotations, Defect> + Send + Sync + 'static,
    ) -> Result<Tracer, MemoryError> {
        let start = self.try_clone()?;
        let finish = self.try_clone()?;
        let tracer = match self.spans.value() {
            Spans::Ordinary(_) => Tracer::new_with_storage(
                &self.controls,
                self.diagnostics.clone(),
                redact,
                move |info| start.start(info, &|| Ok(None), &|_, _| Ok(())),
                move |info| {
                    finish.finish_without_hook(info);
                    Ok(())
                },
            ),
            Spans::Prepared(_) => Tracer::new_with_start_with_storage(
                &self.controls,
                self.diagnostics.clone(),
                move |info| {
                    start.start_prepared(
                        info,
                        |annotations, output| {
                            let redacted = redact(annotations)?;
                            for (key, value) in &redacted {
                                output.push(key, value).map_err(capacity_defect)?;
                            }
                            Ok(())
                        },
                        |_, ()| {
                            Ok(StartData {
                                value: (),
                                retirement: None,
                            })
                        },
                        |_, _, ()| Ok(()),
                    )
                },
                move |info| {
                    finish.finish_without_hook(info);
                    Ok(())
                },
            ),
        }?;
        Ok(self.tracer_diagnostics(tracer))
    }

    /// Decorate the same native spans used by ordinary `span!`.
    ///
    /// `start_native` runs before the span is entered or exposed, allowing a
    /// distributed parent to be attached before SDK span construction. The end
    /// callback observes the full Effect outcome before the last retained handle
    /// is released. Hook failures enter diagnostics through the core tracer.
    /// Neither callback may retain ambient guards across asynchronous work.
    ///
    /// # Errors
    ///
    /// Returns a storage error if backend ownership cannot be retained or the selected frame pool cannot hold the tracer callbacks. Hook errors are reported later through diagnostics.
    pub fn tracer_with_hooks(
        &self,
        redact: impl Fn(&Annotations) -> Result<Annotations, Defect> + Send + Sync + 'static,
        start_native: impl Fn(&tracing::Span, &SpanStart) -> Result<(), Defect> + Send + Sync + 'static,
        finish_native: impl Fn(&tracing::Span, &SpanFinish) -> Result<(), Defect>
        + Send
        + Sync
        + 'static,
    ) -> Result<Tracer, MemoryError> {
        self.tracer_with_admission(redact, || Ok(None), start_native, finish_native)
    }

    /// Keep the admitted provider operation live through all tracked native
    /// span borrows, including the actual native close/export submission.
    ///
    /// # Errors
    ///
    /// Returns a storage error if backend ownership cannot be retained or the selected frame pool cannot hold the tracer callbacks. Provider-admission and hook errors are reported later through diagnostics.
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
        self.tracer_with_admission(
            redact,
            move || admit().map(Some),
            start_native,
            finish_native,
        )
    }

    /// Build an ordinary tracer using the selected span-admission policy and native dispatch.
    fn tracer_with_admission(
        &self,
        redact: impl Fn(&Annotations) -> Result<Annotations, Defect> + Send + Sync + 'static,
        admit: impl Fn() -> Result<Option<SpanAdmission>, Defect> + Send + Sync + 'static,
        start_native: impl Fn(&tracing::Span, &SpanStart) -> Result<(), Defect> + Send + Sync + 'static,
        finish_native: impl Fn(&tracing::Span, &SpanFinish) -> Result<(), Defect>
        + Send
        + Sync
        + 'static,
    ) -> Result<Tracer, MemoryError> {
        let start = self.try_clone()?;
        let finish = self.try_clone()?;
        let tracer = match self.spans.value() {
            Spans::Ordinary(_) => Tracer::new_with_storage(
                &self.controls,
                self.diagnostics.clone(),
                redact,
                move |info| start.start(info, &admit, &start_native),
                move |info| finish.finish(info, &finish_native),
            ),
            Spans::Prepared(_) => Tracer::new_with_start_with_storage(
                &self.controls,
                self.diagnostics.clone(),
                move |info| {
                    start.start_prepared(
                        info,
                        |annotations, output| {
                            let reserved = start.controls.reserve().map_err(capacity_defect)?;
                            let redacted = redact(annotations)?;
                            for (key, value) in &redacted {
                                output.push(key, value).map_err(capacity_defect)?;
                            }
                            Ok(SpanStart {
                                name: info.name.clone(),
                                parent: info.parent.clone(),
                                annotations: SharedAnnotations::from_prepared_owner(
                                    reserved.initialize_shared(redacted),
                                ),
                                time: info.time,
                            })
                        },
                        |_, redacted| {
                            Ok(StartData {
                                value: redacted,
                                retirement: admit()?,
                            })
                        },
                        |span, _, redacted| start_native(span, &redacted),
                    )
                },
                move |info| finish.finish(info, &finish_native),
            ),
        }?;
        Ok(self.tracer_diagnostics(tracer))
    }

    /// Reserve actual span storage before redaction and separately stage any
    /// native integration data before constructing or decorating the span.
    /// The redactor writes to a fixed destination, and checked refusal skips
    /// all subscriber work. Integration captures remain the caller's domain.
    ///
    /// # Errors
    ///
    /// Returns a storage error if backend ownership cannot be retained or the selected frame pool cannot hold the tracer callbacks. Redaction and hook errors are reported later through diagnostics.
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
        self.tracer_with_prepared_admission(
            redact,
            move |info| {
                Ok(StartData {
                    value: before_start(info)?,
                    retirement: None,
                })
            },
            start_native,
            finish_native,
        )
    }

    /// Retain the provider permit with the same physical record as the prepared
    /// native span. The staging value remains scoped to its start callback.
    ///
    /// # Errors
    ///
    /// Returns a storage error if backend ownership cannot be retained or the selected frame pool cannot hold the tracer callbacks. Provider-admission and hook errors are reported later through diagnostics.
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
        self.tracer_with_prepared_admission(
            redact,
            move |info| {
                let (permit, value) = before_start(info)?;
                Ok(StartData {
                    value,
                    retirement: Some(permit),
                })
            },
            start_native,
            finish_native,
        )
    }

    /// Build a prepared tracer using caller-selected redaction and admitted span backing.
    fn tracer_with_prepared_admission<T>(
        &self,
        redact: impl Fn(&Annotations, &mut PreparedSpanAnnotations<'_>) -> Result<(), Defect>
        + Send
        + Sync
        + 'static,
        before_start: impl Fn(&PreparedSpanStart<'_>) -> Result<StartData<T>, Defect>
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
        let start = self.try_clone()?;
        let finish = self.try_clone()?;
        Ok(self.tracer_diagnostics(Tracer::new_with_start_with_storage(
            &self.controls,
            self.diagnostics.clone(),
            move |info| {
                start.start_prepared(info, &redact, |info, ()| before_start(info), &start_native)
            },
            move |info| finish.finish(info, &finish_native),
        )?))
    }

    /// Attach the backend’s diagnostics sink to the constructed tracer.
    fn tracer_diagnostics(&self, tracer: Tracer) -> Tracer {
        match &self.prepared_diagnostics {
            Some(diagnostics) => tracer.with_prepared_diagnostics(diagnostics.clone()),
            None => tracer,
        }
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
    /// Returns a storage error if backend ownership cannot be retained or the selected frame pool cannot hold the logger callbacks. Redaction and emission errors are reported later through diagnostics.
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
            move |event| {
                if !backend.dispatch.enabled(log_event_metadata(event.level)) {
                    return Ok(());
                }
                let parent = event
                    .context
                    .span
                    .as_ref()
                    .map(|id| backend.find(id.as_str()))
                    .transpose()
                    .map_err(capacity_defect)?
                    .flatten();
                let parent_id = parent
                    .as_ref()
                    .and_then(SpanLoan::native)
                    .and_then(tracing::Span::id);
                tracing::dispatcher::with_default(&backend.dispatch, || match event.level {
                    LogLevel::Debug => {
                        event!(parent: parent_id, tracing::Level::DEBUG, message = %event.message, annotations = ?event.context.annotations);
                    }
                    LogLevel::Info => {
                        event!(parent: parent_id, tracing::Level::INFO, message = %event.message, annotations = ?event.context.annotations);
                    }
                    LogLevel::Warn => {
                        event!(parent: parent_id, tracing::Level::WARN, message = %event.message, annotations = ?event.context.annotations);
                    }
                    LogLevel::Error => {
                        event!(parent: parent_id, tracing::Level::ERROR, message = %event.message, annotations = ?event.context.annotations);
                    }
                });
                Ok(())
            },
        )?;
        Ok(match &self.prepared_diagnostics {
            Some(diagnostics) => logger.with_prepared_diagnostics(diagnostics.clone()),
            None => logger,
        })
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
            let native =
                make_span_in_default(parent.as_ref(), &info.name, &info.annotations, info.time);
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
        let info = vacancy.info(info);
        let StartData { value, retirement } = before(&info, redacted)?;
        let parent = info
            .parent
            .map(|id| self.find(id.as_str()))
            .transpose()
            .map_err(capacity_defect)?
            .flatten();
        let native = tracing::dispatcher::with_default(&self.dispatch, || {
            let native = make_span_in_default(parent.as_ref(), info.name, &info, info.time);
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
    fn finish_without_hook(&self, info: &SpanFinish) {
        let owner = match self.spans.value() {
            Spans::Ordinary(spans) => spans.remove(&info.id).map(SpanLoan::Ordinary),
            Spans::Prepared(spans) => spans.remove(&info.id).map(SpanLoan::Prepared),
        };
        if let Some(span) = owner.as_ref().and_then(SpanLoan::native) {
            record_finish(span, info);
        }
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
            Spans::Ordinary(spans) => spans.remove(&info.id).map(SpanLoan::Ordinary),
            Spans::Prepared(spans) => spans.remove(&info.id).map(SpanLoan::Prepared),
        };
        if let Some(span) = owner.as_ref().and_then(SpanLoan::native) {
            record_finish(span, info);
            tracing::dispatcher::with_default(&self.dispatch, || decorate(span, info))?;
        }
        Ok(())
    }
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

    const FIELDS: &[&str] = &["message", "annotations"];
    static DEBUG_SITE: StaticLogCallsite = StaticLogCallsite(&DEBUG_META);
    static DEBUG_META: tracing::Metadata<'static> = tracing::Metadata::new(
        "effect_log_debug",
        module_path!(),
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
        module_path!(),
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
        module_path!(),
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
        module_path!(),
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

/// Construct the native tracing span under the currently active default dispatch.
fn make_span_in_default(
    parent: Option<&SpanLoan>,
    name: &str,
    annotations: &dyn std::fmt::Debug,
    time: std::time::Duration,
) -> tracing::Span {
    let parent = parent
        .and_then(SpanLoan::native)
        .and_then(tracing::Span::id);
    span!(
        parent: parent,
        tracing::Level::INFO,
        stringify!(EffectSpan),
        name = %name,
        annotations = ?annotations,
        started = ?time,
        outcome = tracing::field::Empty,
        cleanup_failed = tracing::field::Empty,
        finished = tracing::field::Empty,
        otel.name = tracing::field::Empty,
        otel.kind = tracing::field::Empty
    )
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
