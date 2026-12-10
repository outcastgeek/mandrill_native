//! Distinct readiness/health/liveness with explicit deadlines and bounded parallelism.
//!
//! Probe provider errors become safe availability states; their details are never
//! serialized into public responses. Defect/interruption/cleanup keep their original
//! Effect outcomes. Completed observations survive an overall collection timeout.

use crate::WebError;
use crate::{effect_die, effect_future, effect_map, effect_map_error, effect_sync};
use effect::memory::{
    Buffer, BufferLease, BufferView, Bytes, FixedVector, MemoryError, PreparedMemory, RegionId,
    SharedSlot, SlotPool,
};
use effect::{Defect, Effect, Exit, HasClock, HasTaskSpawner, LibraryDefect, PreparedUnitCohorts};
use effect::{effect, effect_for_each_concurrent, effect_timeout};
use effect_server::{endpoint, registered, reply, router};
use std::io::{self, Write};
use std::mem::ManuallyDrop;
use std::num::NonZeroUsize;
use std::sync::{Arc, Mutex};
use std::time::Duration;

/// Typed availability configuration/collection failures mapped into application E.
#[derive(Clone, Debug, PartialEq, Eq)]
#[must_use]
pub enum AvailabilityError {
    /// Malformed/duplicate identity or missing readiness selection.
    Definition(
        /// Diagnostic describing the invalid probe definition.
        String,
    ),
    /// Explicit per-probe deadline expired for this safe identity.
    ProbeDeadline(
        /// Name of the probe whose deadline elapsed.
        String,
    ),
    /// Explicit whole-collection deadline expired.
    CollectionDeadline,
    /// The selected native safe response writer rejected output.
    Output,
    /// The selected operational output storage refused admission or writing.
    Memory(
        /// Prepared memory error while admitting the probe.
        MemoryError,
    ),
}
/// Probe responsibility; external dependencies belong in readiness, not shallow liveness.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[must_use]
pub enum ProbeRole {
    /// Safe operational health summary.
    Health,
    /// Whether this instance can accept new application traffic.
    Readiness,
    /// Whether the selected application loop is viable.
    Liveness,
}
/// Public safe probe classification, never a provider exception/body/credential.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[must_use]
pub enum SignalState {
    /// Provider acknowledged the required condition.
    Available,
    /// Provider acknowledged false or returned an expected provider failure.
    Unavailable,
    /// Explicit probe/collection deadline elapsed before settlement.
    TimedOut,
}
/// One inert typed probe definition.
#[must_use]
pub struct Probe<E: Send + 'static, R: Send + Sync + 'static> {
    /// Safe prepared identity selected by the application.
    pub name: Arc<str>,
    /// Distinct selected probe responsibility.
    pub role: ProbeRole,
    /// Required failures reject readiness; optional failures only mark degradation.
    pub required: bool,
    /// Reusable provider Effect; execution is lazy in the selected R.
    pub sample: Effect<bool, E, R>,
}
impl<E: Send + 'static, R: Send + Sync + 'static> Clone for Probe<E, R> {
    /// Share descriptions and identity metadata, never provider errors/results.
    fn clone(&self) -> Self {
        Self {
            name: self.name.clone(),
            role: self.role,
            required: self.required,
            sample: self.sample.clone(),
        }
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> Probe<E, R> {
    /// Prepare a safe probe name without invoking its provider.
    ///
    /// # Errors
    /// Returns a definition error for an empty probe name or one containing control characters.
    pub fn new(
        name: impl Into<Arc<str>>,
        role: ProbeRole,
        required: bool,
        sample: Effect<bool, E, R>,
    ) -> Result<Self, AvailabilityError> {
        let name = name.into();
        if name.is_empty() || name.chars().any(char::is_control) {
            return Err(AvailabilityError::Definition("probe identity".into()));
        }
        Ok(Self {
            name,
            role,
            required,
            sample,
        })
    }
    /// Explicit shallow process viability. This named path makes no claim about
    /// databases/dependencies; callers select their real application loop Effect.
    ///
    /// # Errors
    /// Returns a definition error for an empty probe name or one containing control characters.
    pub fn process_liveness(
        name: impl Into<Arc<str>>,
        viable: Effect<bool, E, R>,
    ) -> Result<Self, AvailabilityError> {
        Self::new(name, ProbeRole::Liveness, true, viable)
    }
}
/// Explicit elapsed collection bounds, independent of runtime timer quanta.
#[derive(Clone, Copy)]
#[must_use]
pub struct ProbeDeadlines {
    /// Deadline for each started signal including owned cancellation/cleanup.
    pub per_probe: Duration,
    /// Deadline for the complete collection, preserving completed observations.
    pub overall: Duration,
}
impl ProbeDeadlines {
    /// Reject zero durations before any probe starts.
    ///
    /// # Errors
    /// Returns a definition error if either collection deadline is zero.
    pub fn validate(self) -> Result<Self, AvailabilityError> {
        if self.per_probe.is_zero() || self.overall.is_zero() {
            return Err(AvailabilityError::Definition("probe deadlines".into()));
        }
        Ok(self)
    }
}
/// Public finite safe observation metadata.
#[derive(Clone, Debug)]
#[must_use]
pub struct SignalReport {
    /// Safe prepared probe identity.
    pub name: Arc<str>,
    /// Whether a failed signal is required for this collection's success.
    pub required: bool,
    /// Safe classification with provider details removed.
    pub state: SignalState,
}
/// Finite role-specific collection result; external service exceptions are excluded.
#[derive(Clone, Debug)]
#[must_use]
pub struct ProbeReport {
    /// Prepared service identity.
    pub service: Arc<str>,
    /// Distinct collection responsibility.
    pub role: ProbeRole,
    /// Required signals and explicit traffic-ready state permit new traffic.
    pub accepting_traffic: bool,
    /// At least one optional/required signal did not acknowledge availability.
    pub degraded: bool,
    /// Completed and timed-out safe observations in declaration order.
    pub signals: Vec<SignalReport>,
}

/// Prepared finite probe report list serialized during status updates.
type ReportSlot = Mutex<FixedVector<'static, SignalReport>>;
/// Prepared finite byte destinations for operational response encoding.
type OutputSlots = SlotPool<'static, Buffer<'static>>;

/// Independent operational headroom for report assembly and encoded replies.
pub struct PreparedAvailability<E: Send + 'static> {
    /// Prepared finite signal lists retained during probe collection.
    reports: SlotPool<'static, ReportSlot>,
    /// Prepared finite report response destinations.
    output: Arc<OutputSlots>,
    /// Prepared parallel collection capacity retaining full collection outcomes.
    cohorts: Arc<PreparedUnitCohorts<CollectionFailure<E>>>,
}

impl<E: Send + 'static> PreparedAvailability<E> {
    /// Layout bytes for the two physical pools, excluding allocator overhead.
    ///
    /// # Errors
    /// Returns a layout or arithmetic error if report, output, or cohort backing cannot be represented.
    pub fn storage_bytes(
        calls: NonZeroUsize,
        probes: NonZeroUsize,
        output_bytes: Bytes,
    ) -> Result<Bytes, MemoryError> {
        let reports = std::alloc::Layout::array::<SignalReport>(probes.get())
            .map_err(|_| MemoryError::InvalidLayout)?;
        SlotPool::<ReportSlot>::storage_bytes(calls.get())?
            .checked_add(Bytes::new(reports.size()).checked_mul(calls.get())?)?
            .checked_add(OutputSlots::storage_bytes(calls.get())?)?
            .checked_add(output_bytes.checked_mul(calls.get())?)?
            .checked_add(PreparedUnitCohorts::<CollectionFailure<E>>::storage_bytes(
                calls, probes, probes,
            )?)
    }

    /// Provision independent report and output slots before accepting traffic.
    ///
    /// # Errors
    /// Returns the actual layout, arithmetic, or regional allocation refusal while provisioning the workspace.
    pub fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        calls: NonZeroUsize,
        probes: NonZeroUsize,
        output_bytes: Bytes,
    ) -> Result<Self, MemoryError> {
        Self::storage_bytes(calls, probes, output_bytes)?;
        Ok(Self {
            reports: memory.slots(region, calls.get(), |_| {
                FixedVector::prepare(memory.allocator(region)?, probes.get()).map(Mutex::new)
            })?,
            output: Arc::new(memory.buffers(region, calls.get(), output_bytes)?),
            cohorts: Arc::new(PreparedUnitCohorts::prepare(
                memory, region, calls, probes, probes,
            )?),
        })
    }
}

/// Shared prepared report list cleared by its final retained owner.
struct PreparedSignals(ManuallyDrop<SharedSlot<'static, ReportSlot>>);
impl PreparedSignals {
    /// Retain the same collected signal list, propagating prepared ownership refusal.
    fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self(ManuallyDrop::new(self.slot().try_clone()?)))
    }

    /// Borrow the prepared report slot retained by this signal owner.
    fn slot(&self) -> &SharedSlot<'static, ReportSlot> {
        &self.0
    }
}
impl Drop for PreparedSignals {
    /// Clear the signal list only when its final prepared owner retires.
    fn drop(&mut self) {
        // SAFETY: this destructor takes the mandatory shared owner exactly once.
        let slot = unsafe { ManuallyDrop::take(&mut self.0) };
        if let Some(mut slot) = slot.into_last() {
            slot.get_mut()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .clear();
        }
    }
}

/// Ordinary or prepared shared ownership of the mutable finite probe report set.
enum ReportSignals {
    Ordinary(Arc<Mutex<Vec<SignalReport>>>),
    Prepared(PreparedSignals),
}
impl ReportSignals {
    /// Retain the same collected signal list, propagating prepared ownership refusal.
    fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(match self {
            Self::Ordinary(signals) => Self::Ordinary(Arc::clone(signals)),
            Self::Prepared(signals) => Self::Prepared(signals.try_clone()?),
        })
    }

    /// Borrow the collected signal slice while its metadata lock prevents concurrent updates.
    fn with<T>(&self, use_signals: impl FnOnce(&[SignalReport]) -> T) -> T {
        match self {
            Self::Ordinary(signals) => use_signals(
                &signals
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner),
            ),
            Self::Prepared(signals) => use_signals(
                signals
                    .slot()
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner)
                    .as_slice(),
            ),
        }
    }

    /// Update the indexed probe report directly in O(1) without scanning signal names.
    fn record(&self, index: usize, state: SignalState) {
        let update = |signals: &mut [SignalReport]| {
            if let Some(report) = signals.get_mut(index) {
                report.state = state;
            }
        };
        match self {
            Self::Ordinary(signals) => update(
                &mut signals
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner),
            ),
            Self::Prepared(signals) => update(
                signals
                    .slot()
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner)
                    .as_mut_slice(),
            ),
        }
    }

    /// Move ordinary reports or copy the finite prepared projection into an owned public report vector.
    fn into_ordinary(self) -> Vec<SignalReport> {
        match self {
            Self::Ordinary(signals) => std::mem::take(
                &mut *signals
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner),
            ),
            prepared @ Self::Prepared(_) => prepared.with(<[SignalReport]>::to_vec),
        }
    }
}

/// Collected service/role result retaining its selected finite signal report owner.
struct CollectedReport {
    /// Safe application-selected service identity in this report.
    service: Arc<str>,
    /// Operational role selecting this probe collection.
    role: ProbeRole,
    /// Collected traffic-readiness decision for the selected role.
    accepting_traffic: bool,
    /// Whether collected signals indicate degraded operation.
    degraded: bool,
    /// Finite named probe statuses retained through report rendering.
    signals: ReportSignals,
}
/// Probe outcome channel used to provision caller-owned timeout scope storage.
pub enum ProbeFailure<E> {
    /// Original expected provider error, not exposed through public report fields.
    Expected(
        /// Expected application error returned by the health check.
        E,
    ),
    /// Named explicit deadline failure.
    Deadline(
        /// Name of the probe whose deadline elapsed.
        Arc<str>,
    ),
    /// Scope or interpreter admission refused the probe before it ran.
    Memory(
        /// Prepared memory error during the probe path.
        MemoryError,
    ),
}
/// Collection outcome channel used to provision caller-owned scope storage.
pub enum CollectionFailure<E> {
    /// Original expected collection failure.
    Domain(
        /// Mapped application error from a probe.
        E,
    ),
    /// Application-mapped collection deadline failure.
    Deadline(
        /// Application error returned by the deadline mapper.
        E,
    ),
    /// Collection construction or execution backing was refused.
    Memory(
        /// Prepared memory error returned by probe admission.
        MemoryError,
    ),
}

impl<E> CollectionFailure<E> {
    /// Restore the original domain/deadline error or apply the selected memory-error mapper.
    fn into_error(self, errors: &dyn Fn(AvailabilityError) -> E) -> E {
        match self {
            Self::Domain(error) | Self::Deadline(error) => error,
            Self::Memory(error) => errors(AvailabilityError::Memory(error)),
        }
    }
}

/// Caller-selected storage and execution for the two existing scope boundaries.
pub struct AvailabilityScopes<E: Send + 'static, R: Send + Sync + 'static> {
    /// Effect construction backing for the whole probe collection boundary.
    pub collection_storage: effect::EffectConstruction<R, CollectionFailure<E>>,
    /// Scope execution authority restoring collection outcomes and cleanup.
    pub collection_execution: effect::PreparedScopedExecution<CollectionFailure<E>>,
    /// Effect construction backing for each admitted individual probe.
    pub probe_storage: effect::EffectConstruction<R, ProbeFailure<E>>,
    /// Scope execution authority preserving each probe's typed outcome and cleanup.
    pub probe_execution: effect::PreparedScopedExecution<ProbeFailure<E>>,
}

/// Ordered probes for one operational responsibility paired with their report slot indices.
type IndexedProbeList<E, R> = Arc<[(usize, Probe<E, R>)]>;

/// Inert complete operational policy; nonempty readiness is mandatory.
#[must_use]
pub struct Availability<E: Send + 'static, R: Send + Sync + 'static> {
    /// Retained collection/probe construction authority or its original capture refusal.
    scopes: Result<effect::memory::SharedFrameValue<AvailabilityScopes<E, R>>, MemoryError>,
    /// Prepared service identity shown by safe writers/application renderers.
    service: Arc<str>,
    /// Startup partitions keep the declaration order and report slot index for each responsibility.
    probes: [IndexedProbeList<E, R>; 3],
    /// Caller-supplied elapsed per-signal/overall bounds.
    deadlines: ProbeDeadlines,
    /// Positive bounded concurrent probe count.
    parallelism: NonZeroUsize,
    /// Application error mapping for own deadline/configuration paths.
    errors: Arc<dyn Fn(AvailabilityError) -> E + Send + Sync>,
    /// Explicitly authorized operator registrations, absent unless selected.
    dashboard: Option<crate::dashboard::ProtectedDashboard<E, R>>,
    /// Optional independently prepared finite operational response buffers.
    prepared_output: Option<Arc<SlotPool<'static, Buffer<'static>>>>,
    /// Optional shared prepared collection and report backing.
    workspace: Option<Arc<PreparedAvailability<E>>>,
}
impl<E: Send + 'static, R: Send + Sync + 'static> Clone for Availability<E, R> {
    /// Share immutable definitions/callbacks without copying errors or spawning work.
    fn clone(&self) -> Self {
        Self {
            scopes: self
                .scopes
                .as_ref()
                .map_err(|error| *error)
                .and_then(effect::memory::SharedFrameValue::try_clone),
            service: self.service.clone(),
            probes: self.probes.clone(),
            deadlines: self.deadlines,
            parallelism: self.parallelism,
            errors: self.errors.clone(),
            dashboard: self.dashboard.clone(),
            prepared_output: self.prepared_output.clone(),
            workspace: self.workspace.clone(),
        }
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> Availability<E, R> {
    /// Validate service/probe identities and nonempty readiness before startup.
    ///
    /// # Errors
    /// Returns a definition error for invalid or duplicate identities, missing readiness probes, or invalid deadlines.
    pub fn new(
        scopes: AvailabilityScopes<E, R>,
        service: impl Into<Arc<str>>,
        errors: impl Fn(AvailabilityError) -> E + Send + Sync + 'static,
        probes: Vec<Probe<E, R>>,
        deadlines: ProbeDeadlines,
        parallelism: NonZeroUsize,
        traffic_ready: Option<Effect<bool, E, R>>,
    ) -> Result<Self, AvailabilityError> {
        let service = service.into();
        if service.is_empty() || service.chars().any(char::is_control) {
            return Err(AvailabilityError::Definition(
                "service/nonempty readiness".into(),
            ));
        }
        let mut names = std::collections::BTreeSet::new();
        let (mut health, mut readiness, mut liveness) = (Vec::new(), Vec::new(), Vec::new());
        let mut first_probe_error: Option<&'static str> = None;
        let mut reserved_traffic = false;
        for probe in probes {
            if probe.name.is_empty() || probe.name.chars().any(char::is_control) {
                first_probe_error.get_or_insert("probe identity");
            } else if !names.insert((probe.role as u8, probe.name.clone())) {
                first_probe_error.get_or_insert("duplicate probe identity");
            }
            if traffic_ready.is_some()
                && probe.role == ProbeRole::Readiness
                && probe.name.as_ref() == "traffic readiness"
            {
                reserved_traffic = true;
            }
            match probe.role {
                ProbeRole::Health => {
                    let index = health.len();
                    health.push((index, probe));
                }
                ProbeRole::Readiness => {
                    let index = readiness.len();
                    readiness.push((index, probe));
                }
                ProbeRole::Liveness => {
                    let index = liveness.len();
                    liveness.push((index, probe));
                }
            }
        }
        if readiness.is_empty() {
            return Err(AvailabilityError::Definition(
                "service/nonempty readiness".into(),
            ));
        }
        if let Some(error) = first_probe_error {
            return Err(AvailabilityError::Definition(error.into()));
        }
        if reserved_traffic {
            return Err(AvailabilityError::Definition(
                "traffic readiness probe identity is reserved when selected".into(),
            ));
        }
        let deadlines = deadlines.validate()?;
        if let Some(sample) = traffic_ready {
            let index = readiness.len();
            readiness.push((
                index,
                Probe {
                    name: Arc::from("traffic readiness"),
                    role: ProbeRole::Readiness,
                    required: true,
                    sample,
                },
            ));
        }
        let storage = scopes
            .collection_storage
            .try_clone()
            .map_err(AvailabilityError::Memory)?;
        let scopes = storage.capture(scopes).map_err(AvailabilityError::Memory)?;
        Ok(Self {
            scopes: Ok(scopes),
            service,
            probes: [health.into(), readiness.into(), liveness.into()],
            deadlines,
            parallelism,
            errors: Arc::new(errors),
            dashboard: None,
            prepared_output: None,
            workspace: None,
        })
    }
    /// Attach prepared operator-authorized routes. No dashboard renderers/access
    /// policy or visible labels are manufactured by availability collection.
    pub fn with_dashboard(mut self, dashboard: crate::dashboard::ProtectedDashboard<E, R>) -> Self {
        self.dashboard = Some(dashboard);
        self
    }
    /// Select independent finite response storage for all availability aliases.
    /// The actual buffer is admitted before any probe executes.
    pub fn with_prepared_output(mut self, output: Arc<SlotPool<'static, Buffer<'static>>>) -> Self {
        self.prepared_output = Some(output);
        self
    }
    /// Select independent operational report and output ownership for the mounted aliases.
    pub fn with_prepared_workspace(mut self, workspace: Arc<PreparedAvailability<E>>) -> Self {
        self.prepared_output = Some(workspace.output.clone());
        self.workspace = Some(workspace);
        self
    }
    /// Mount the six reference aliases using existing Server registration. These
    /// paths are protocol identities from `effect.server_web`, not operational quotas.
    ///
    /// # Errors
    /// Returns native Server route, method, registration, or memory failure while constructing the aliases.
    pub fn routes(&self) -> Result<effect_server::Router<E, R>, effect_server::ServerError>
    where
        R: HasClock + HasTaskSpawner + effect_server::HasRequest,
    {
        let methods = effect_server::HttpMethodSet::new(vec![http::Method::GET])?;
        let mut router = router! {}?;
        for (path, role) in [
            ("/health", ProbeRole::Health),
            ("/healthz", ProbeRole::Health),
            ("/ready", ProbeRole::Readiness),
            ("/readyz", ProbeRole::Readiness),
            ("/live", ProbeRole::Liveness),
            ("/livez", ProbeRole::Liveness),
        ] {
            router = router! {
                source: router,
                methods(methods.clone(), path, registered! {
                    endpoint(endpoint! { effect(self.reply(role)) }),
                }),
            }?;
        }
        if let Some(dashboard) = &self.dashboard {
            router = router! {
                source: router,
                include(dashboard.clone().routes()),
            }?;
        }
        Ok(router)
    }
    /// Collect one responsibility. Each signal runs on the selected core provider;
    /// completed observations survive overall timeout after cancelled losers join.
    /// This compatibility method returns an owned Vec. The mounted prepared
    /// reply keeps the selected report rows until encoding is complete.
    pub fn collect(&self, role: ProbeRole) -> Effect<ProbeReport, E, R>
    where
        R: HasClock + HasTaskSpawner,
    {
        effect_map! {
            program: self.collect_report(role),
            map: |report: CollectedReport| ProbeReport {
                service: report.service,
                role: report.role,
                accepting_traffic: report.accepting_traffic,
                degraded: report.degraded,
                signals: report.signals.into_ordinary(),
            },
        }
    }

    /// Run the selected probe cohort under the shared collection deadline and aggregate finite status.
    fn collect_report(&self, role: ProbeRole) -> Effect<CollectedReport, E, R>
    where
        R: HasClock + HasTaskSpawner,
    {
        let definition = self.clone();
        effect_future! {
            exit_with_context; body: move |env: Arc<R>, context| {
                let definition = definition.clone();
                async move {
                    let scopes = match &definition.scopes {
                        Ok(scopes) => scopes.value(),
                        Err(error) => return Exit::Fail((definition.errors)(AvailabilityError::Memory(*error))),
                    };
                    let [health, readiness, liveness] = &definition.probes;
                    let selected = match role {
                        ProbeRole::Health => health,
                        ProbeRole::Readiness => readiness,
                        ProbeRole::Liveness => liveness,
                    };
                    let reports = match definition.reserve_reports(selected) {
                        Ok(reports) => reports,
                        Err(error) => return Exit::Fail((definition.errors)(AvailabilityError::Memory(error))),
                    };
                    let shared_reports = match reports.try_clone() {
                        Ok(reports) => reports,
                        Err(error) => return Exit::Fail((definition.errors)(AvailabilityError::Memory(error))),
                    };
                    let collection_storage = match scopes.collection_storage.try_clone() {
                        Ok(storage) => storage,
                        Err(error) => return Exit::Fail((definition.errors)(AvailabilityError::Memory(error))),
                    };
                    let observer = definition.clone();
                    let probes = selected.clone();
                    let errors = definition.errors.clone();
                    let program = if let Some(workspace) = &definition.workspace {
                        workspace.cohorts.run(
                            probes.len(),
                            definition.parallelism,
                            CollectionFailure::Memory,
                            move |index| {
                                let Some((slot_index, probe)) = probes.get(index) else {
                                    return effect_die! { defect: Defect::from(LibraryDefect::ParallelResultMissing), };
                                };
                                let reports = match shared_reports.try_clone() {
                                    Ok(reports) => reports,
                                    Err(error) => return Effect::construction_refused(&collection_storage, error),
                                };
                                effect_map_error! {
                                    program: observer.observe_probe(*slot_index, probe, reports),
                                    map: CollectionFailure::Domain,
                                }
                            },
                        )
                    } else {
                        effect_map! {
                            program: effect_for_each_concurrent! {
                                shared;
                                storage: &scopes.collection_storage,
                                execution: &scopes.collection_execution,
                                concurrency: definition.parallelism,
                                values: probes,
                                body: move |entry| {
                                    let reports = match shared_reports.try_clone() {
                                        Ok(reports) => reports,
                                        Err(error) => return Effect::construction_refused(&collection_storage, error),
                                    };
                                    effect_map_error! {
                                        program: observer.observe_probe(entry.0, &entry.1, reports),
                                        map: CollectionFailure::Domain,
                                    }
                                },
                            },
                            map: |_| (),
                        }
                    };
                    let collection = effect_timeout! {
                        storage: &scopes.collection_storage,
                        execution: &scopes.collection_execution,
                        program: program,
                        duration: definition.deadlines.overall,
                        on_timeout: move || CollectionFailure::Deadline(errors(AvailabilityError::CollectionDeadline)),
                    };
                    match effect::effect! { run_in_context; context: context, program: collection, environment: env, }.await {
                        Exit::Success(()) | Exit::Fail(CollectionFailure::Deadline(_)) => {}
                        Exit::Fail(error) => return Exit::Fail(error.into_error(&*definition.errors)),
                        Exit::Die(defect) => return Exit::Die(defect),
                        Exit::Interrupted => return Exit::Interrupted,
                        Exit::FinalizationFailed(failure) => {
                            return Exit::<CollectedReport, _>::FinalizationFailed(failure)
                                .map_error(|error| error.into_error(&*definition.errors));
                        }
                    }
                    let (accepting_traffic, degraded) = reports.with(summarize_signals);
                    Exit::Success(CollectedReport {
                        service: definition.service.clone(), role, accepting_traffic, degraded, signals: reports,
                    })
                }
            },
        }
    }

    /// Reserve the finite report list before individual probe execution.
    fn reserve_reports(
        &self,
        probes: &[(usize, Probe<E, R>)],
    ) -> Result<ReportSignals, MemoryError> {
        let reports = probes.iter().map(|(_, probe)| SignalReport {
            name: probe.name.clone(),
            required: probe.required,
            state: SignalState::TimedOut,
        });
        let Some(workspace) = &self.workspace else {
            return Ok(ReportSignals::Ordinary(Arc::new(Mutex::new(
                reports.collect(),
            ))));
        };
        let mut slot = workspace.reports.checkout()?;
        let table = slot
            .get_mut()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if probes.len() > table.capacity() {
            return Err(MemoryError::NoSlot);
        }
        for report in reports {
            if table.push(report).is_err() {
                table.clear();
                return Err(MemoryError::NoSlot);
            }
        }
        Ok(ReportSignals::Prepared(PreparedSignals(ManuallyDrop::new(
            slot.share(),
        ))))
    }

    /// Execute one probe and record its indexed health state in the already reserved report set.
    fn observe_probe(
        &self,
        index: usize,
        probe: &Probe<E, R>,
        reports: ReportSignals,
    ) -> Effect<(), E, R>
    where
        R: HasClock + HasTaskSpawner,
    {
        let scopes = match &self.scopes {
            Ok(scopes) => scopes.value(),
            Err(error) => {
                return effect::effect_from_result! { once; result: Err((self.errors)(AvailabilityError::Memory(*error))), };
            }
        };
        let deadline_name = probe.name.clone();
        let errors = self.errors.clone();
        let program = effect_timeout! {
            storage: &scopes.probe_storage,
            execution: &scopes.probe_execution,
            program: effect_map_error! { program: probe.sample.clone(), map: ProbeFailure::Expected, },
            duration: self.deadlines.per_probe,
            on_timeout: move || ProbeFailure::Deadline(deadline_name.clone()),
        };
        effect! {
            bind;
            program: effect_map_error! { program: program.materialize_exit(), map: |never| match never {}, },
            body: move |exit| {
                let state = match exit {
                    Exit::Success(true) => SignalState::Available,
                    Exit::Success(false) | Exit::Fail(ProbeFailure::Expected(_)) => SignalState::Unavailable,
                    Exit::Fail(ProbeFailure::Deadline(_)) => SignalState::TimedOut,
                    Exit::Fail(ProbeFailure::Memory(error)) => return effect::effect_from_result! { once; result: Err(errors(AvailabilityError::Memory(error))), },
                    Exit::Die(defect) => return effect_die! { defect: defect, },
                    Exit::Interrupted => return crate::restore_exit(Exit::Interrupted),
                    Exit::FinalizationFailed(failure) => {
                        let errors = errors.clone();
                        return crate::restore_exit(
                            Exit::<(), _>::FinalizationFailed(failure).map_error(move |error| match error {
                                ProbeFailure::Expected(error) => error,
                                ProbeFailure::Memory(error) => errors(AvailabilityError::Memory(error)),
                                ProbeFailure::Deadline(name) => errors(AvailabilityError::ProbeDeadline(name.to_string())),
                            }),
                        );
                    }
                };
                reports.record(index, state);
                effect_sync! { body { () }, }
            },
        }
    }

    /// Native finite reply uses a direct safe JSON writer. Only prepared identities,
    /// roles/states/booleans enter the response; no serde serialization of E occurs.
    pub fn reply(&self, role: ProbeRole) -> Effect<effect_server::Reply<E, R>, E, R>
    where
        R: HasClock + HasTaskSpawner,
    {
        let errors = self.errors.clone();
        let output = self.prepared_output.clone();
        let collection = self.collect_report(role);
        effect_future! {
            exit_with_context; body: move |env, context| {
                let errors = errors.clone();
                let output = output.clone();
                let collection = collection.clone();
                async move {
                    let output = match output {
                        Some(pool) => match pool.checkout() {
                            Ok(mut buffer) => {
                                buffer.clear();
                                ProbeOutput::Prepared { buffer, failure: None }
                            }
                            Err(error) => return Exit::Fail(errors(AvailabilityError::Memory(error))),
                        },
                        None => ProbeOutput::Ordinary(Vec::new()),
                    };
                    match effect::effect! { run_in_context; context: context, program: collection, environment: env, }.await {
                        Exit::Success(report) => match format_report(&report, output) {
                            Ok(reply) => Exit::Success(reply),
                            Err(error) => Exit::Fail(errors(error)),
                        },
                        Exit::Fail(error) => Exit::Fail(error),
                        Exit::Die(defect) => Exit::Die(defect),
                        Exit::Interrupted => Exit::Interrupted,
                        Exit::FinalizationFailed(failure) => Exit::FinalizationFailed(failure),
                    }
                }
            },
        }
    }
}

/// Summarize traffic acceptance and degradation across collected signals in a single pass.
fn summarize_signals(signals: &[SignalReport]) -> (bool, bool) {
    let mut accepting_traffic = true;
    let mut degraded = false;
    for signal in signals {
        if signal.state != SignalState::Available {
            degraded = true;
            if signal.required {
                accepting_traffic = false;
            }
        }
    }
    (accepting_traffic, degraded)
}

/// Ordinary or prepared finite response encoder destination.
enum ProbeOutput {
    Ordinary(Vec<u8>),
    Prepared {
        /// Exclusive admitted response bytes for report encoding.
        buffer: BufferLease<'static>,
        /// First bounded report-output memory refusal.
        failure: Option<MemoryError>,
    },
}

impl Write for ProbeOutput {
    /// Append a complete report fragment within its selected output backing and retain capacity refusal.
    fn write(&mut self, input: &[u8]) -> io::Result<usize> {
        match self {
            Self::Ordinary(output) => output.extend_from_slice(input),
            Self::Prepared { buffer, failure } => {
                if let Err(error) = buffer.extend_from_slice(input) {
                    *failure = Some(error);
                    return Err(io::ErrorKind::WriteZero.into());
                }
            }
        }
        Ok(input.len())
    }

    /// Finish directly written in-memory output without an additional flush operation.
    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

/// Render one collected report using the selected operational output pool.
fn format_report<E: Send + 'static, R: Send + Sync + 'static>(
    report: &CollectedReport,
    mut output: ProbeOutput,
) -> Result<effect_server::Reply<E, R>, AvailabilityError> {
    if report
        .signals
        .with(|signals| write_report(report, signals, &mut output))
        .is_err()
    {
        return Err(match output {
            ProbeOutput::Prepared {
                failure: Some(error),
                ..
            } => AvailabilityError::Memory(error),
            ProbeOutput::Prepared { failure: None, .. } | ProbeOutput::Ordinary(_) => {
                AvailabilityError::Output
            }
        });
    }
    let media = http::HeaderValue::from_static("application/json");
    let reply = match output {
        ProbeOutput::Prepared { buffer, .. } => {
            reply! { lease(BufferView::new(buffer.share()), media) }
        }
        ProbeOutput::Ordinary(bytes) => reply! { bytes(bytes.into(), media) },
    };
    let status = effect_server::BodyStatus::new(if report.accepting_traffic {
        http::StatusCode::OK
    } else {
        http::StatusCode::SERVICE_UNAVAILABLE
    })
    .map_err(|_| AvailabilityError::Output)?;
    Ok(reply! {
        status(status),
        header(http::header::CACHE_CONTROL, http::HeaderValue::from_static("no-store")),
        source(reply),
    })
}

/// Write a JSON-quoted string directly when no byte requires escaping, falling back to `serde_json`.
fn write_json_string(value: &str, output: &mut impl Write) -> io::Result<()> {
    let bytes = value.as_bytes();
    if !bytes
        .iter()
        .any(|&byte| byte < 0x20 || byte == b'"' || byte == b'\\')
    {
        output.write_all(b"\"")?;
        output.write_all(bytes)?;
        return output.write_all(b"\"");
    }
    serde_json::to_writer(&mut *output, value).map_err(io::Error::other)
}

/// Encode safe finite report metadata and signal states into the supplied writer.
fn write_report(
    report: &CollectedReport,
    signals: &[SignalReport],
    output: &mut impl Write,
) -> io::Result<()> {
    output.write_all(b"{\"service\":")?;
    write_json_string(report.service.as_ref(), output)?;
    output.write_all(match report.role {
        ProbeRole::Health => b",\"role\":\"health\",\"acceptingTraffic\":",
        ProbeRole::Readiness => b",\"role\":\"readiness\",\"acceptingTraffic\":",
        ProbeRole::Liveness => b",\"role\":\"liveness\",\"acceptingTraffic\":",
    })?;
    output.write_all(match (report.accepting_traffic, report.degraded) {
        (true, true) => b"true,\"degraded\":true,\"signals\":[",
        (true, false) => b"true,\"degraded\":false,\"signals\":[",
        (false, true) => b"false,\"degraded\":true,\"signals\":[",
        (false, false) => b"false,\"degraded\":false,\"signals\":[",
    })?;
    for (index, signal) in signals.iter().enumerate() {
        output.write_all(if index == 0 {
            b"{\"name\":"
        } else {
            b",{\"name\":"
        })?;
        write_json_string(signal.name.as_ref(), output)?;
        output.write_all(match (signal.required, signal.state) {
            (true, SignalState::Available) => b",\"required\":true,\"state\":\"available\"}",
            (true, SignalState::Unavailable) => b",\"required\":true,\"state\":\"unavailable\"}",
            (true, SignalState::TimedOut) => b",\"required\":true,\"state\":\"timedOut\"}",
            (false, SignalState::Available) => b",\"required\":false,\"state\":\"available\"}",
            (false, SignalState::Unavailable) => b",\"required\":false,\"state\":\"unavailable\"}",
            (false, SignalState::TimedOut) => b",\"required\":false,\"state\":\"timedOut\"}",
        })?;
    }
    output.write_all(b"]}")
}

/// Map static web configuration failures without selecting another error/runtime engine.
impl From<WebError> for AvailabilityError {
    /// Preserve the policy identity as a safe definition error.
    fn from(error: WebError) -> Self {
        Self::Definition(error.to_string())
    }
}

/// Safe category display excludes all provider errors and observation payloads.
impl std::fmt::Display for AvailabilityError {
    /// Render only configuration identity and named elapsed deadline categories.
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Definition(name) => write!(f, "invalid availability definition: {name}"),
            Self::ProbeDeadline(name) => write!(f, "probe deadline: {name}"),
            Self::CollectionDeadline => f.write_str("availability collection deadline"),
            Self::Output => f.write_str("availability output"),
            Self::Memory(error) => error.fmt(f),
        }
    }
}
impl std::error::Error for AvailabilityError {}
/// Prepared and checked nested operational descriptions retain their typed failure.
pub trait IntoAvailability<E: Send + 'static, R: Send + Sync + 'static> {
    /// Resolve inert configuration before host startup, without sampling probes.
    ///
    /// # Errors
    /// Returns the selected availability configuration failure without sampling probes.
    fn into_availability(self) -> Result<Availability<E, R>, AvailabilityError>;
}
impl<E: Send + 'static, R: Send + Sync + 'static> IntoAvailability<E, R> for Availability<E, R> {
    /// A previously checked description needs no provider work.
    fn into_availability(self) -> Result<Self, AvailabilityError> {
        Ok(self)
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> IntoAvailability<E, R>
    for Result<Availability<E, R>, AvailabilityError>
{
    /// Nested macro configuration errors remain typed startup failures.
    fn into_availability(self) -> Self {
        self
    }
}
