//! SDK ownership and joined shutdown using core scopes and selected blocking work.

use crate::NativeError;
use crate::{
    effect_future, effect_map_error, effect_scope_acquire, effect_try_blocking,
    effect_uninterruptible, otel,
};
use effect::{
    Deferred, Effect, Exit, HasBlockingExecutor, PreparedAdmissionError, PreparedProviderAdmission,
    ResourceValue, Scope,
};
use effect_tracing::SpanAdmission;
use opentelemetry_sdk::logs::{LoggerProviderBuilder, SdkLoggerProvider};
use opentelemetry_sdk::metrics::{MeterProviderBuilder, SdkMeterProvider};
use opentelemetry_sdk::trace::{SdkTracerProvider, TracerProviderBuilder};
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

/// Prepared batch admission, encoded export storage, and SDK exporter adapters.
mod prepared_export;
/// Prepared provider acquisition, shared close completion, and retained observer outcomes.
mod prepared_lifecycle;
/// Independently admitted native flush and shutdown commands with bounded failure reports.
mod prepared_shutdown;
pub use prepared_export::{
    ExportBuffer, ExportConfigurationError, PreparedBatchLimits, PreparedExport,
    PreparedExportBatch, PreparedExportCapacity, PreparedProviderLimits,
};
pub use prepared_lifecycle::{
    PreparedOwnedProviders, PreparedProviderLifecycle, PreparedProviderLifecycleError,
};
pub use prepared_shutdown::{
    PreparedLifecycleCause, PreparedLifecycleError, PreparedLifecycleFailure, PreparedShutdown,
    PreparedShutdownRefusal, PreparedShutdownWorkers,
};

/// Native signal identity used by lifecycle diagnostics.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Signal {
    /// Official trace SDK and its processors/exporters.
    Traces,
    /// Official meter SDK and its readers/exporters.
    Metrics,
    /// Official logging SDK and its processors/exporters.
    Logs,
}

/// The exact lifecycle operation that failed.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum LifecyclePhase {
    /// Native builder/configuration/acquisition failed.
    Acquire,
    /// Force-flush failed before provider shutdown.
    Flush,
    /// Native provider shutdown failed.
    Shutdown,
}

/// Original typed cause; SDK failures retain their native error variants.
#[derive(Clone, Debug)]
pub enum LifecycleCause {
    /// Official SDK error shared without flattening to absence/success.
    Sdk(
        #[doc = "Original typed cause retained for this failure."]
        Arc<opentelemetry_sdk::error::OTelSdkError>,
    ),
    /// Checked native configuration callback failure or caught panic.
    Native(#[doc = "Original typed cause retained for this failure."] NativeError),
    /// Caller-supplied shutdown budget elapsed before this native operation.
    BudgetExpired,
}

/// One primary/acquisition/flush/shutdown failure in observation order.
#[derive(Clone, Debug)]
pub struct LifecycleFailure {
    /// Provider whose acknowledgment failed.
    pub signal: Signal,
    /// The actual failing lifecycle boundary.
    pub phase: LifecyclePhase,
    /// Retained native cause, without application payload serialization.
    pub cause: LifecycleCause,
}

/// Ordered nonempty lifecycle failures shared by all concurrent close observers.
#[derive(Clone, Debug)]
enum LifecycleFailures {
    /// Retain the ordered lifecycle failures through shared ownership.
    Shared(
        #[doc = "Shared owner retaining the selected native resource or ordered failure records."]
        Arc<[LifecycleFailure]>,
    ),
    /// Retain the single lifecycle failure directly in the report value.
    Inline(
        #[doc = "Single lifecycle failure stored inline when shared report retention is unavailable."]
         [LifecycleFailure; 1],
    ),
}
impl std::ops::Deref for LifecycleFailures {
    /// Underlying resource exposed through this ownership wrapper.
    type Target = [LifecycleFailure];
    /// Borrow the selected retained resource without changing its ownership state.
    fn deref(&self) -> &[LifecycleFailure] {
        match self {
            Self::Shared(failures) => failures,
            Self::Inline(failures) => failures,
        }
    }
}
#[derive(Clone, Debug)]
/// Ordered provider lifecycle failures together with any failure to retain their report.
pub struct LifecycleError {
    /// First failure is the primary native failure, followed by cleanup failures.
    failures: LifecycleFailures,
}
impl LifecycleError {
    // Retention can refuse before any SDK call. Keep that one native memory
    // cause inline rather than allocating diagnostic Vec/Arc backing on refusal.
    /// Construct a lifecycle failure for report-memory refusal in the indicated phase.
    const fn memory(error: effect::memory::MemoryError, phase: LifecyclePhase) -> Self {
        Self {
            failures: LifecycleFailures::Inline([LifecycleFailure {
                signal: Signal::Traces,
                phase,
                cause: LifecycleCause::Native(NativeError::Memory(error)),
            }]),
        }
    }

    /// Borrow the ordered failures; shared errors copy no business payload.
    #[must_use]
    pub fn failures(&self) -> &[LifecycleFailure] {
        &self.failures
    }
    /// Construct only after a failing native boundary has produced evidence.
    fn from_failures(failures: Vec<LifecycleFailure>) -> Self {
        Self {
            failures: LifecycleFailures::Shared(failures.into()),
        }
    }
}
impl std::fmt::Display for LifecycleError {
    /// Summarize phases/count without dumping provider configuration or attributes.
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        if let Some(first) = self.failures.first() {
            write!(
                f,
                "telemetry lifecycle failed at {:?}/{:?}; {} retained failures",
                first.signal,
                first.phase,
                self.failures.len()
            )
        } else {
            f.write_str("telemetry lifecycle failure record is empty")
        }
    }
}
impl std::error::Error for LifecycleError {}

/// Explicit SDK shutdown policy with a caller-supplied total time budget.
#[derive(Clone, Copy, Debug)]
pub struct ShutdownPolicy {
    /// Remaining budget is passed into each official `shutdown_with_timeout`.
    budget: Duration,
    /// Caller chooses whether force-flush is attempted before shutdown.
    flush: bool,
}
impl ShutdownPolicy {
    /// Require a positive native shutdown budget; no arbitrary library timeout.
    ///
    /// The SDK's `force_flush` API has no timeout argument, and SDK 0.32.1's meter
    /// provider ignores its shutdown timeout. The caller must select processors/
    /// readers with bounded behavior. Each shutdown receives the remaining budget
    /// (zero after expiry) and release is attempted for every acquired signal.
    /// It cannot forcibly interrupt a running synchronous SDK callback.
    ///
    /// # Errors
    /// Returns a native configuration error if the shutdown budget is zero.
    pub fn new(budget: Duration, flush_before_shutdown: bool) -> Result<Self, NativeError> {
        if budget.is_zero() {
            return Err(NativeError::Native(effect::Defect::new(
                "SDK shutdown budget must be positive",
            )));
        }
        Ok(Self {
            budget,
            flush: flush_before_shutdown,
        })
    }
    /// Borrow the shutdown budget in duration units, with no epoch interpretation.
    #[must_use]
    pub const fn budget(&self) -> Duration {
        self.budget
    }
}

/// Capability state controlling access to ordinary admission or prepared export storage.
enum ProviderAccess {
    /// Use the ordinary shared ownership or admission route.
    Ordinary(
        #[doc = "Selected admission authority retained while provider operations are accepted."]
        effect::ProviderAdmission,
    ),
    /// Use explicitly provisioned fixed storage and admission.
    Prepared(
        #[doc = "Selected admission authority retained while provider operations are accepted."]
        PreparedProviderAdmission,
    ),
}

/// The native trace, metric, and log providers acquired and closed as one lifecycle.
type NativeProviders = (SdkTracerProvider, SdkMeterProvider, SdkLoggerProvider);

/// Retained host-owned SDK handles; no extension shutdown occurs on this value.
///
/// The host must retain its original SDK owners until all borrowed work settles.
/// The SDK itself shuts down on its last owner drop. Cloning this adapter merely
/// shares provider handles; it is not acquisition or a new application runtime.
pub struct BorrowedProviders {
    /// Native SDK trace handle; no exporter is constructed here.
    traces: SdkTracerProvider,
    /// Native SDK meter handle and its selected reader integration.
    metrics: SdkMeterProvider,
    /// Native SDK logging handle used by the official tracing appender.
    logs: SdkLoggerProvider,
    /// Core admission joins in-flight checked SDK operations before owned shutdown.
    access: ProviderAccess,
}
impl BorrowedProviders {
    /// Share the SDK handles and retain the same provider admission with checked ownership.
    ///
    /// # Errors
    /// Returns the actual memory refusal if lifecycle or admission ownership
    /// cannot be retained.
    pub fn try_clone(&self) -> Result<Self, effect::memory::MemoryError> {
        let access = match &self.access {
            ProviderAccess::Ordinary(admission) => ProviderAccess::Ordinary(admission.try_clone()?),
            ProviderAccess::Prepared(admission) => ProviderAccess::Prepared(admission.try_clone()?),
        };
        Ok(Self::with_access(
            (self.traces.clone(), self.metrics.clone(), self.logs.clone()),
            access,
        ))
    }

    /// Borrow providers by sharing their handles; retain the originals in the host.
    ///
    /// # Errors
    /// Returns the actual memory refusal if the independent admission owner
    /// cannot be allocated.
    pub fn new(
        traces: &SdkTracerProvider,
        metrics: &SdkMeterProvider,
        logs: &SdkLoggerProvider,
    ) -> Result<Self, effect::memory::MemoryError> {
        let admission = effect::ProviderAdmission::try_new(effect::AdmissionCapacity::Unbounded)?;
        Ok(Self::with_access(
            (traces.clone(), metrics.clone(), logs.clone()),
            ProviderAccess::Ordinary(admission),
        ))
    }

    /// Wrap the acquired native provider tuple with its selected access policy.
    fn with_access((traces, metrics, logs): NativeProviders, access: ProviderAccess) -> Self {
        Self {
            traces,
            metrics,
            logs,
            access,
        }
    }

    /// Reject new extension native operations once owned shutdown starts.
    /// Host-borrowed shutdown remains the host's responsibility.
    ///
    /// # Errors
    /// Returns `NativeError::ProviderClosed` once owned shutdown closes admission.
    pub fn ensure_open(&self) -> Result<(), NativeError> {
        let open = match &self.access {
            ProviderAccess::Ordinary(admission) => admission.is_open(),
            ProviderAccess::Prepared(admission) => admission.is_open(),
        };
        if open {
            Ok(())
        } else {
            Err(NativeError::ProviderClosed)
        }
    }

    /// Reserve a native invocation atomically with owned close admission.
    /// The core permit is retained until synchronous callback/export observation ends.
    pub(crate) fn admit(&self) -> Result<SpanAdmission, NativeError> {
        match &self.access {
            ProviderAccess::Ordinary(admission) => admission
                .admit()
                .map(SpanAdmission::Ordinary)
                .map_err(Self::admission_error),
            ProviderAccess::Prepared(admission) => admission
                .admit()
                .map(SpanAdmission::Prepared)
                .map_err(|error| match error {
                    PreparedAdmissionError::Admission(error) => Self::admission_error(error),
                    // This admission path only retains already-prepared count state.
                    PreparedAdmissionError::Memory(_) => {
                        Self::admission_error(effect::AdmissionError::Overflow)
                    }
                }),
        }
    }

    /// Map native provider admission refusal into the adapter’s native error representation.
    fn admission_error(error: effect::AdmissionError) -> NativeError {
        match error {
            effect::AdmissionError::Closed => NativeError::ProviderClosed,
            effect::AdmissionError::Full | effect::AdmissionError::Overflow => {
                NativeError::Native(effect::Defect::from(error))
            }
        }
    }

    /// Force-flush only the SDK provider selected by the signal kind.
    fn flush_signal(&self, signal: Signal) -> opentelemetry_sdk::error::OTelSdkResult {
        match signal {
            Signal::Logs => self.logs.force_flush(),
            Signal::Traces => self.traces.force_flush(),
            Signal::Metrics => self.metrics.force_flush(),
        }
    }

    /// Shut down the selected SDK provider using the remaining shared timeout budget.
    fn shutdown_signal(
        &self,
        signal: Signal,
        timeout: Duration,
    ) -> opentelemetry_sdk::error::OTelSdkResult {
        match signal {
            Signal::Logs => self.logs.shutdown_with_timeout(timeout),
            Signal::Traces => self.traces.shutdown_with_timeout(timeout),
            Signal::Metrics => self.metrics.shutdown_with_timeout(timeout),
        }
    }
    /// Borrow native trace configuration; caller explicitly owns native escape use.
    #[must_use]
    pub const fn tracer(&self) -> &SdkTracerProvider {
        &self.traces
    }
    /// Borrow native meter/provider for observable instruments and custom scopes.
    #[must_use]
    pub const fn meter(&self) -> &SdkMeterProvider {
        &self.metrics
    }
    /// Borrow native log provider for official appender/subscriber composition.
    #[must_use]
    pub const fn logger(&self) -> &SdkLoggerProvider {
        &self.logs
    }

    /// Check and force-flush host-owned signals without claiming shutdown ownership.
    /// All three signals are attempted and typed failures remain ordered.
    pub fn flush<R>(&self) -> Effect<(), LifecycleError, R>
    where
        R: HasBlockingExecutor + Send + Sync + 'static,
    {
        let providers = self.try_clone();
        effect_try_blocking! {
        body: move |_| {
            let providers = providers.as_ref()
                .map_err(|error| LifecycleError::memory(*error, LifecyclePhase::Flush))?;
            let _permit = providers.admit().map_err(|error| {
                LifecycleError::from_failures(vec![LifecycleFailure {
                    signal: Signal::Traces,
                    phase: LifecyclePhase::Flush,
                    cause: LifecycleCause::Native(error),
                }])
            })?;
            let mut failures = Vec::new();
            flush_all(providers, &mut failures);
            result(failures)
        }, on_error: std::convert::identity, }
    }
}

/// Native factory callbacks are reusable configuration, not reusable live owners.
#[derive(Clone)]
pub struct ProviderFactories {
    /// Caller configures resources/sampling/processors/exporters on the official builder.
    trace:
        Arc<dyn Fn(TracerProviderBuilder) -> Result<SdkTracerProvider, NativeError> + Send + Sync>,
    /// Caller selects native readers, aggregation/views and exporter runtime contract.
    meter: Arc<dyn Fn(MeterProviderBuilder) -> Result<SdkMeterProvider, NativeError> + Send + Sync>,
    /// Caller selects log processors/exporters without any implicit collector.
    logger:
        Arc<dyn Fn(LoggerProviderBuilder) -> Result<SdkLoggerProvider, NativeError> + Send + Sync>,
    /// Admission control retained until accepted work settles.
    admission: effect::AdmissionCapacity,
}
impl ProviderFactories {
    /// Supply all native SDK hooks; factories execute only on Effect acquisition.
    #[must_use]
    ///
    /// # Errors
    /// Returns the actual memory refusal if the independent admission owner
    /// cannot be allocated.
    pub fn new(
        trace: impl Fn(TracerProviderBuilder) -> Result<SdkTracerProvider, NativeError>
        + Send
        + Sync
        + 'static,
        meter: impl Fn(MeterProviderBuilder) -> Result<SdkMeterProvider, NativeError>
        + Send
        + Sync
        + 'static,
        logger: impl Fn(LoggerProviderBuilder) -> Result<SdkLoggerProvider, NativeError>
        + Send
        + Sync
        + 'static,
    ) -> Self {
        Self {
            trace: Arc::new(trace),
            meter: Arc::new(meter),
            logger: Arc::new(logger),
            admission: effect::AdmissionCapacity::Unbounded,
        }
    }
}

/// One owned SDK acquisition with one canonical close result.
pub struct OwnedProviders {
    /// Complete retained set with one shared admission owner.
    providers: BorrowedProviders,
    /// Admission control retained until accepted work settles.
    admission: effect::ProviderAdmission,
    /// Core deferred joins concurrent close without a new lifecycle interpreter.
    closing: Arc<Mutex<Option<Deferred<(), LifecycleError>>>>,
    /// Every observer joins the policy chosen at acquisition, not its own timeout.
    policy: ShutdownPolicy,
}
impl OwnedProviders {
    /// Retain all lifecycle controls before publishing another owned view.
    ///
    /// # Errors
    /// Returns the actual memory refusal if lifecycle or admission ownership
    /// cannot be retained.
    pub fn try_clone(&self) -> Result<Self, effect::memory::MemoryError> {
        Ok(Self {
            providers: self.providers.try_clone()?,
            admission: self.admission.try_clone()?,
            closing: Arc::clone(&self.closing),
            policy: self.policy,
        })
    }

    /// Acquire fresh providers on the blocking capability selected by `R`.
    ///
    /// Partial acquisition is already owned before the next factory runs. Failure
    /// explicitly shuts down acquired providers and retains primary plus cleanup
    /// errors. Callers of this low-level entry must arrange `close` through a scope.
    pub fn start<R>(
        factories: ProviderFactories,
        policy: ShutdownPolicy,
    ) -> Effect<Self, LifecycleError, R>
    where
        R: HasBlockingExecutor + Send + Sync + 'static,
    {
        effect_uninterruptible! { program: effect_try_blocking! { body: move |_| build(&factories, policy), on_error: std::convert::identity, }, }
    }

    /// Acquire into an existing core scope; release is registered before acquisition.
    /// Body success, error, defect and interruption retain ordered shutdown failure.
    pub fn acquire<R>(
        scope: Scope<LifecycleError>,
        factories: ProviderFactories,
        policy: ShutdownPolicy,
    ) -> Effect<ResourceValue<Self>, LifecycleError, R>
    where
        R: HasBlockingExecutor + Send + Sync + 'static,
    {
        let acquired = effect_scope_acquire! {
        scope: scope, acquire: otel! { start; factories: factories, shutdown: policy, }, release: |providers| {
                    otel! { close; source: providers, }
                },
        };
        drop(scope);
        acquired
    }

    /// Acquire in an application's existing typed scope with explicit error mapping.
    /// Both acquisition and ordered release failures use the same selected mapping;
    /// native lifecycle causes remain inspectable before the application wraps them.
    pub fn acquire_with_error<E, R>(
        scope: Scope<E>,
        factories: ProviderFactories,
        policy: ShutdownPolicy,
        on_error: impl Fn(LifecycleError) -> E + Send + Sync + 'static,
    ) -> Effect<ResourceValue<Self>, E, R>
    where
        E: Send + 'static,
        R: HasBlockingExecutor + Send + Sync + 'static,
    {
        let on_error = Arc::new(on_error);
        let acquire_error = Arc::clone(&on_error);
        let acquisition = effect_map_error! {
            program: otel! { start; factories: factories, shutdown: policy, },
            map: move |error| acquire_error(error),
        };
        let acquired = effect_scope_acquire! {
        scope: scope, acquire: acquisition, release: move |providers| {
                    let on_error = Arc::clone(&on_error);
                    effect_map_error! { program: otel! { close; source: providers, }, map: move |error| on_error(error), }
                },
        };
        drop(scope);
        acquired
    }

    /// Share checked native handles with a scoped application environment.
    /// These handles do not transfer the shutdown owner; close revokes admission.
    ///
    /// # Errors
    /// Returns the actual memory refusal if provider admission cannot be retained.
    pub fn borrowed(&self) -> Result<BorrowedProviders, effect::memory::MemoryError> {
        self.providers.try_clone()
    }

    /// Close exactly once and join the canonical complete Effect exit concurrently.
    ///
    /// Protected blocking cleanup runs through `R`. A physically abandoned driver
    /// does not acknowledge shutdown: retain the Effect scope/run owner through
    /// settlement. Only the small lifecycle error record is shared/copied when
    /// observers reconstitute its typed exit; application payloads are untouched.
    pub fn close<R>(&self) -> Effect<(), LifecycleError, R>
    where
        R: HasBlockingExecutor + Send + Sync + 'static,
    {
        let owned = self.try_clone();
        effect_uninterruptible! {
            program: effect_future! {
            exit_with_context; body: move |env: Arc<R>, context| {
            let owned = owned.as_ref().map_err(|error| *error).and_then(Self::try_clone);
            async move {
                let owned = match owned {
                    Ok(owned) => owned,
                    Err(error) => return Exit::Fail(LifecycleError::memory(error, LifecyclePhase::Shutdown)),
                };
                // Reserve the shutdown view before publishing the first closer
                // or revoking provider admission. The worker then takes a move.
                let shutdown_providers = match owned.providers.try_clone() {
                    Ok(providers) => providers,
                    Err(error) => return Exit::Fail(LifecycleError::memory(error, LifecyclePhase::Shutdown)),
                };
                let shutdown_admission = match owned.admission.try_clone() {
                    Ok(admission) => admission,
                    Err(error) => return Exit::Fail(LifecycleError::memory(error, LifecyclePhase::Shutdown)),
                };
                let (completion, drain) = {
                    let mut closing = owned
                        .closing
                        .lock()
                        .unwrap_or_else(std::sync::PoisonError::into_inner);
                    if let Some(completion) = closing.as_ref().cloned() {
                        drop(closing);
                        (completion, None)
                    } else {
                        let completion = Deferred::new();
                        *closing = Some(completion.clone());
                        drop(closing);
                        (completion, Some(shutdown_admission.stop_owned()))
                    }
                };
                if let Some(drain) = drain {
                    let outcome = if let Err(error) = drain.wait().await { Exit::Die(effect::Defect::new(error.to_string())) } else {
                        let providers = shutdown_providers;
                        let policy = owned.policy;
                        let close = effect_try_blocking! {
                            body: move |_| {
                                let mut failures = Vec::new();
                                let started = Instant::now();
                                if policy.flush {
                                    flush_all(&providers, &mut failures);
                                }
                                shutdown_all(&providers, started, policy, &mut failures);
                                result(failures)
                            }, on_error: std::convert::identity, };
                        effect::effect! {
                            run_in_context; context: context, program: close, environment: Arc::clone(&env),
                        }.await
                    };
                    // Publish even a provider-admission defect so every waiter joins it.
                    let published = effect::effect! {
                        run_in_context; context: context,
                        program: effect::effect! { deferred_complete; source: completion, outcome: outcome, },
                        environment: Arc::clone(&env),
                    }.await;
                    if let Exit::Die(defect) = published {
                        return Exit::Die(defect);
                    }
                }
                match effect::effect! {
                    run_in_context; context: context,
                    program: effect::effect! { deferred_await_shared; source: completion, },
                    environment: env,
                }.await {
                    Exit::Success(shared) => shared.with(Clone::clone).unwrap_or_else(Exit::Die),
                    Exit::Fail(error) => Exit::Fail(error),
                    Exit::Die(defect) => Exit::Die(defect),
                    Exit::Interrupted => Exit::Interrupted,
                    Exit::FinalizationFailed(errors) => Exit::FinalizationFailed(errors),
                }
            }
        }, }, }
    }
}

/// Catch configuration panics at acquisition without losing existing owned handles.
fn factory<T>(
    signal: Signal,
    action: impl FnOnce() -> Result<T, NativeError>,
) -> Result<T, LifecycleFailure> {
    let value = catch_unwind(AssertUnwindSafe(action))
        .unwrap_or_else(|panic| Err(NativeError::Native(effect::Defect::from_panic(panic))));
    value.map_err(|error| LifecycleFailure {
        signal,
        phase: LifecyclePhase::Acquire,
        cause: LifecycleCause::Native(error),
    })
}

/// Incremental construction with explicit partial rollback and no collector defaults.
fn build(
    factories: &ProviderFactories,
    policy: ShutdownPolicy,
) -> Result<OwnedProviders, LifecycleError> {
    let admission = effect::ProviderAdmission::try_new(factories.admission)
        .map_err(|error| LifecycleError::memory(error, LifecyclePhase::Acquire))?;
    let borrowed_admission = admission
        .try_clone()
        .map_err(|error| LifecycleError::memory(error, LifecyclePhase::Acquire))?;
    let closing = Arc::new(Mutex::new(None));
    let native = build_providers(factories, policy)?;
    let providers =
        BorrowedProviders::with_access(native, ProviderAccess::Ordinary(borrowed_admission));
    Ok(OwnedProviders {
        providers,
        admission,
        closing,
        policy,
    })
}

/// Acquire trace, metric, and log SDK providers in order and close earlier acquisitions if a later one fails.
fn build_providers(
    factories: &ProviderFactories,
    policy: ShutdownPolicy,
) -> Result<NativeProviders, LifecycleError> {
    let traces = factory(Signal::Traces, || {
        (factories.trace)(SdkTracerProvider::builder())
    })
    .map_err(|failure| LifecycleError::from_failures(vec![failure]))?;
    let metrics = match factory(Signal::Metrics, || {
        (factories.meter)(SdkMeterProvider::builder())
    }) {
        Ok(metrics) => metrics,
        Err(failure) => {
            let mut failures = vec![failure];
            sdk_call(
                Signal::Traces,
                LifecyclePhase::Shutdown,
                &mut failures,
                || traces.shutdown_with_timeout(policy.budget),
            );
            return Err(LifecycleError::from_failures(failures));
        }
    };
    let logs = match factory(Signal::Logs, || {
        (factories.logger)(SdkLoggerProvider::builder())
    }) {
        Ok(logs) => logs,
        Err(failure) => {
            let mut failures = vec![failure];
            let started = Instant::now();
            shutdown_one(Signal::Traces, started, policy, &mut failures, |budget| {
                traces.shutdown_with_timeout(budget)
            });
            shutdown_one(Signal::Metrics, started, policy, &mut failures, |budget| {
                metrics.shutdown_with_timeout(budget)
            });
            return Err(LifecycleError::from_failures(failures));
        }
    };
    Ok((traces, metrics, logs))
}

/// Provider shutdown order used when closing the acquired telemetry lifecycle.
const TERMINAL_SIGNALS: [Signal; 3] = [Signal::Logs, Signal::Traces, Signal::Metrics];

/// Attempt every native flush so a first failure never suppresses later signals.
fn flush_all(providers: &BorrowedProviders, failures: &mut Vec<LifecycleFailure>) {
    for signal in TERMINAL_SIGNALS {
        sdk_call(signal, LifecyclePhase::Flush, failures, || {
            providers.flush_signal(signal)
        });
    }
}
/// Release all provider owners in declared log/trace/meter order.
fn shutdown_all(
    providers: &BorrowedProviders,
    started: Instant,
    policy: ShutdownPolicy,
    failures: &mut Vec<LifecycleFailure>,
) {
    for signal in TERMINAL_SIGNALS {
        shutdown_one(signal, started, policy, failures, |budget| {
            providers.shutdown_signal(signal, budget)
        });
    }
}
/// Pass the remaining duration and attempt release even after the budget expires.
fn shutdown_one(
    signal: Signal,
    started: Instant,
    policy: ShutdownPolicy,
    failures: &mut Vec<LifecycleFailure>,
    action: impl FnOnce(Duration) -> opentelemetry_sdk::error::OTelSdkResult,
) {
    let remaining = policy.budget.saturating_sub(started.elapsed());
    if remaining.is_zero() {
        failures.push(LifecycleFailure {
            signal,
            phase: LifecyclePhase::Shutdown,
            cause: LifecycleCause::BudgetExpired,
        });
    }
    sdk_call(signal, LifecyclePhase::Shutdown, failures, || {
        action(remaining)
    });
}
/// SDK errors and callback panics remain typed, ordered, and independently retained.
fn sdk_call(
    signal: Signal,
    phase: LifecyclePhase,
    failures: &mut Vec<LifecycleFailure>,
    action: impl FnOnce() -> opentelemetry_sdk::error::OTelSdkResult,
) {
    let cause = match catch_unwind(AssertUnwindSafe(action)) {
        Ok(Ok(())) => return,
        Ok(Err(error)) => LifecycleCause::Sdk(Arc::new(error)),
        Err(panic) => {
            LifecycleCause::Native(NativeError::Native(effect::Defect::from_panic(panic)))
        }
    };
    failures.push(LifecycleFailure {
        signal,
        phase,
        cause,
    });
}
/// Complete success or preserve all actual failures as one structured error.
fn result(failures: Vec<LifecycleFailure>) -> Result<(), LifecycleError> {
    if failures.is_empty() {
        Ok(())
    } else {
        Err(LifecycleError::from_failures(failures))
    }
}
