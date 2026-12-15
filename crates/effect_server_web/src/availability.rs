//! Distinct readiness/health/liveness with explicit deadlines and bounded parallelism.
//!
//! Probe provider errors become safe availability states; their details are never
//! serialized into public responses. Defect/interruption/cleanup keep their original
//! Effect outcomes. Completed observations survive an overall collection timeout.

use crate::WebError;
use crate::{effect_die, effect_future, effect_map};
use effect::memory::{
    Buffer, BufferLease, BufferView, Bytes, FixedVector, MemoryError, PreparedMemory,
    RegionAllocator, RegionId, SharedSlot, SlotPool,
};
use effect::{
    Defect, Effect, EffectConstruction, Exit, HasClock, HasTaskSpawner, LibraryDefect,
    PreparedUnitCohorts,
};
use effect::{effect_for_each_concurrent, effect_timeout};
use effect_server::{endpoint, registered, reply, router};
use std::alloc::Layout;
use std::io::{self, Write};
use std::mem::ManuallyDrop;
use std::num::NonZeroUsize;
use std::sync::{Arc, Mutex};
use std::time::Duration;

/// Standardized probe identity used by [`Availability::new`] when a traffic-readiness
/// gate is supplied. Callers may override this name via
/// [`Availability::new_with_traffic_readiness_name`].
pub const TRAFFIC_READINESS_PROBE_NAME: &str = "traffic readiness";

/// Standard HTTP operational probe path aliases mounted by [`Availability::routes`].
///
/// These follow the Kubernetes / cloud-native HTTP probe convention (`/health`, `/healthz`,
/// `/ready`, `/readyz`, `/live`, `/livez`). Callers needing custom paths can construct an
/// explicit [`AvailabilityPaths`] and pass it to [`Availability::routes_at`].
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[must_use]
pub struct AvailabilityPaths {
    /// Primary operational health path.
    pub health: &'static str,
    /// Secondary operational health alias.
    pub health_alias: &'static str,
    /// Primary traffic-readiness path.
    pub readiness: &'static str,
    /// Secondary traffic-readiness alias.
    pub readiness_alias: &'static str,
    /// Primary process-liveness path.
    pub liveness: &'static str,
    /// Secondary process-liveness alias.
    pub liveness_alias: &'static str,
}

impl AvailabilityPaths {
    /// Standard operational probe paths (`/health`, `/healthz`, `/ready`, `/readyz`, `/live`, `/livez`).
    pub const fn standard() -> Self {
        Self {
            health: "/health",
            health_alias: "/healthz",
            readiness: "/ready",
            readiness_alias: "/readyz",
            liveness: "/live",
            liveness_alias: "/livez",
        }
    }

    /// Ordered `(path, role)` pairs mounted for this operational probe surface.
    pub const fn entries(self) -> [(&'static str, ProbeRole); 6] {
        [
            (self.health, ProbeRole::Health),
            (self.health_alias, ProbeRole::Health),
            (self.readiness, ProbeRole::Readiness),
            (self.readiness_alias, ProbeRole::Readiness),
            (self.liveness, ProbeRole::Liveness),
            (self.liveness_alias, ProbeRole::Liveness),
        ]
    }
}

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

/// Fixed top-level pools allocated inside [`PreparedUnitCohorts::prepare`]:
/// `states`, `launches`, `frames` cells, `cancellation` bank, `cleanup` pool, `cleanup` frames.
const COHORT_FIXED_POOL_ALLOCS: usize = 6;
/// Per-call allocations inside [`PreparedUnitCohorts::prepare`]:
/// 3 state vectors (`workers`, `jobs`, `failures`) + 2 `Event` allocs + 1 launch vector
/// + 3 coordinator/build frames (`BUILD_INPUT_FRAMES_PER_CALL + COORDINATOR_WAIT_FRAMES_PER_CALL`)
/// + 1 cleanup buffer vector + 1 cleanup frame = 11.
const COHORT_PER_CALL_ALLOCS: usize = 11;
/// Per-(call, probe) allocations inside [`PreparedUnitCohorts::prepare`]:
/// 3 worker frames + 2 nested evaluation frames + 2 detached cancellation allocations = 7.
const COHORT_PER_CALL_PROBE_ALLOCS: usize = 7;

/// Independent operational headroom for report assembly and encoded replies.
pub struct PreparedAvailability<E: Send + 'static> {
    /// Prepared finite signal lists retained during probe collection.
    reports: SlotPool<'static, ReportSlot>,
    /// Prepared finite report response destinations.
    output: OutputSlots,
    /// Prepared parallel collection capacity retaining full collection outcomes.
    cohorts: PreparedUnitCohorts<CollectionFailure<E>>,
}

impl<E: Send + 'static> PreparedAvailability<E> {
    /// Retain another handle to this prepared operational workspace without allocating.
    ///
    /// # Errors
    /// Returns `MemoryError::OwnerLimit` if any underlying regional pool cannot retain another handle.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            reports: self.reports.try_clone()?,
            output: self.output.try_clone()?,
            cohorts: self.cohorts.try_clone()?,
        })
    }

    /// Layout bytes for the physical pools, excluding allocator overhead.
    ///
    /// # Errors
    /// Returns a layout or arithmetic error if report, output, or cohort backing cannot be represented.
    pub fn storage_bytes(
        calls: NonZeroUsize,
        probes: NonZeroUsize,
        output_bytes: Bytes,
    ) -> Result<Bytes, MemoryError> {
        let reports =
            Layout::array::<SignalReport>(probes.get()).map_err(|_| MemoryError::InvalidLayout)?;
        SlotPool::<ReportSlot>::storage_bytes(calls.get())?
            .checked_add(Bytes::new(reports.size()).checked_mul(calls.get())?)?
            .checked_add(OutputSlots::storage_bytes(calls.get())?)?
            .checked_add(output_bytes.checked_mul(calls.get())?)?
            .checked_add(PreparedUnitCohorts::<CollectionFailure<E>>::storage_bytes(
                calls, probes, probes,
            )?)
    }

    /// Exact fresh-partition demand (including allocator headers and alignment) for [`Self::prepare`].
    ///
    /// # Errors
    /// Returns a layout or arithmetic-overflow error if the combined workspace demand cannot be represented.
    pub fn partition_demand(
        calls: NonZeroUsize,
        probes: NonZeroUsize,
        output_bytes: Bytes,
    ) -> Result<crate::PartitionDemand, MemoryError> {
        let reports = crate::slot_pool_partition_demand::<ReportSlot>(calls.get())?.checked_add(
            crate::fixed_vector_partition_demand::<SignalReport>(probes.get())?
                .checked_mul(calls.get())?,
        )?;
        let output = crate::buffer_pool_partition_demand(calls.get(), output_bytes)?;
        let call_probes = calls
            .get()
            .checked_mul(probes.get())
            .ok_or(MemoryError::ArithmeticOverflow)?;
        let cohort_allocs = COHORT_FIXED_POOL_ALLOCS
            .checked_add(
                calls
                    .get()
                    .checked_mul(COHORT_PER_CALL_ALLOCS)
                    .ok_or(MemoryError::ArithmeticOverflow)?,
            )
            .and_then(|count| {
                count.checked_add(call_probes.checked_mul(COHORT_PER_CALL_PROBE_ALLOCS)?)
            })
            .ok_or(MemoryError::ArithmeticOverflow)?;
        let cohort_align =
            std::mem::align_of::<CollectionFailure<E>>().max(std::mem::align_of::<usize>());
        let align_layout = Layout::from_size_align(cohort_align, cohort_align)
            .map_err(|_| MemoryError::InvalidLayout)?;
        let per_alloc_overhead = RegionAllocator::fresh_partition_capacity(align_layout)?
            .get()
            .checked_sub(cohort_align)
            .ok_or(MemoryError::InvalidLayout)?;
        let cohort_payload =
            PreparedUnitCohorts::<CollectionFailure<E>>::storage_bytes(calls, probes, probes)?;
        let cohort_bytes = cohort_payload
            .checked_add(Bytes::new(per_alloc_overhead).checked_mul(cohort_allocs)?)?;
        let cohorts = crate::PartitionDemand {
            bytes: cohort_bytes,
            alignment: cohort_align,
            allocations: cohort_allocs,
        };
        reports.checked_add(output)?.checked_add(cohorts)
    }

    /// Provision independent report, output, and cohort slots before accepting traffic.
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
            output: memory.buffers(region, calls.get(), output_bytes)?,
            cohorts: PreparedUnitCohorts::prepare(memory, region, calls, probes, probes)?,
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

/// Caller-selected storage and execution for availability collection and probe boundaries.
pub struct AvailabilityScopes<E: Send + 'static, R: Send + Sync + 'static> {
    /// Effect construction backing for top-level `collect`, `collect_report`, and `reply` Effects.
    pub storage: EffectConstruction<R, E>,
    /// Effect construction backing for the whole probe collection boundary.
    pub collection_storage: EffectConstruction<R, CollectionFailure<E>>,
    /// Scope execution authority restoring collection outcomes and cleanup.
    pub collection_execution: effect::PreparedScopedExecution<CollectionFailure<E>>,
    /// Effect construction backing for each admitted individual probe.
    pub probe_storage: EffectConstruction<R, ProbeFailure<E>>,
    /// Scope execution authority preserving each probe's typed outcome and cleanup.
    pub probe_execution: effect::PreparedScopedExecution<ProbeFailure<E>>,
}

impl<E: Send + 'static, R: Send + Sync + 'static> AvailabilityScopes<E, R> {
    /// Number of operational route aliases mounted by [`Availability::routes`].
    const ROUTE_ALIASES: usize = 6;
    /// Persistent startup recipes per mounted alias (`collect_report` + `reply`).
    const RECIPES_PER_ALIAS: usize = 2;
    /// Per-call collection recipes (`PreparedUnitCohorts::run` + collection timeout).
    const RECIPES_PER_CALL: usize = 2;
    /// Per-probe recipes (`observe_probe` inner + per-probe timeout + `observe_probe` outer).
    const RECIPES_PER_PROBE: usize = 3;

    /// Retain another handle to all scope construction and execution authorities without allocating.
    ///
    /// # Errors
    /// Returns a regional ownership refusal if any underlying pool or execution handle cannot be retained.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            storage: self.storage.try_clone()?,
            collection_storage: self.collection_storage.try_clone()?,
            collection_execution: self.collection_execution.try_clone()?,
            probe_storage: self.probe_storage.try_clone()?,
            probe_execution: self.probe_execution.try_clone()?,
        })
    }

    /// Exact recipe-frame count required across `storage`, `collection_storage`, and `probe_storage`
    /// for 1 captured [`AvailabilityScopes`], 6 mounted aliases, and `calls` concurrent collections
    /// of up to `probes` probes each.
    ///
    /// # Errors
    /// Returns `MemoryError::ArithmeticOverflow` if the combined count overflows `usize`.
    pub fn recipe_frame_count(
        calls: NonZeroUsize,
        probes: NonZeroUsize,
    ) -> Result<usize, MemoryError> {
        let startup = 1_usize
            .checked_add(Self::ROUTE_ALIASES * Self::RECIPES_PER_ALIAS)
            .ok_or(MemoryError::ArithmeticOverflow)?;
        let per_call = Self::RECIPES_PER_CALL
            .checked_add(
                probes
                    .get()
                    .checked_mul(Self::RECIPES_PER_PROBE)
                    .ok_or(MemoryError::ArithmeticOverflow)?,
            )
            .ok_or(MemoryError::ArithmeticOverflow)?;
        startup
            .checked_add(
                calls
                    .get()
                    .checked_mul(per_call)
                    .ok_or(MemoryError::ArithmeticOverflow)?,
            )
            .ok_or(MemoryError::ArithmeticOverflow)
    }

    /// Minimum recipe-frame payload bytes for a shared `FramePool` backing [`AvailabilityScopes`]
    /// capture and framed availability Effects (excluding allocator header overhead).
    ///
    /// # Errors
    /// Returns a layout or arithmetic-overflow error if the frame pool backing cannot be sized.
    pub fn storage_bytes(
        calls: NonZeroUsize,
        probes: NonZeroUsize,
        frame_layout: Layout,
    ) -> Result<Bytes, MemoryError> {
        let frames = Self::recipe_frame_count(calls, probes)?;
        let layout = crate::layout_envelope(&[Layout::new::<Self>(), frame_layout])?;
        effect::memory::FramePool::storage_bytes(frames, layout)
    }

    /// Exact fresh-partition demand (including allocator headers and alignment) for a shared
    /// `FramePool` backing [`AvailabilityScopes`] capture and framed availability Effects.
    ///
    /// # Errors
    /// Returns a layout or arithmetic-overflow error if the partition demand cannot be represented.
    pub fn partition_demand(
        calls: NonZeroUsize,
        probes: NonZeroUsize,
        frame_layout: Layout,
    ) -> Result<crate::PartitionDemand, MemoryError> {
        let frames = Self::recipe_frame_count(calls, probes)?;
        let layout = crate::layout_envelope(&[Layout::new::<Self>(), frame_layout])?;
        crate::frame_pool_partition_demand(frames, layout)
    }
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
    prepared_output: Option<Result<OutputSlots, MemoryError>>,
    /// Optional shared prepared collection and report backing.
    workspace: Option<Result<PreparedAvailability<E>, MemoryError>>,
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
            prepared_output: self.prepared_output.as_ref().map(|output| {
                output
                    .as_ref()
                    .map_err(|error| *error)
                    .and_then(SlotPool::try_clone)
            }),
            workspace: self.workspace.as_ref().map(|workspace| {
                workspace
                    .as_ref()
                    .map_err(|error| *error)
                    .and_then(PreparedAvailability::try_clone)
            }),
        }
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> Availability<E, R> {
    /// Retain this availability policy fallibly without propagating deferred clone refusals.
    ///
    /// # Errors
    /// Returns a regional ownership refusal if scopes, output, or workspace handles cannot be retained.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        let scopes = self
            .scopes
            .as_ref()
            .map_err(|error| *error)
            .and_then(effect::memory::SharedFrameValue::try_clone)?;
        let prepared_output = self
            .prepared_output
            .as_ref()
            .map(|output| {
                output
                    .as_ref()
                    .map_err(|error| *error)
                    .and_then(SlotPool::try_clone)
            })
            .transpose()?
            .map(Ok);
        let workspace = self
            .workspace
            .as_ref()
            .map(|workspace| {
                workspace
                    .as_ref()
                    .map_err(|error| *error)
                    .and_then(PreparedAvailability::try_clone)
            })
            .transpose()?
            .map(Ok);
        Ok(Self {
            scopes: Ok(scopes),
            service: self.service.clone(),
            probes: self.probes.clone(),
            deadlines: self.deadlines,
            parallelism: self.parallelism,
            errors: self.errors.clone(),
            dashboard: self.dashboard.clone(),
            prepared_output,
            workspace,
        })
    }

    /// Validate service/probe identities and nonempty readiness before startup, using
    /// [`TRAFFIC_READINESS_PROBE_NAME`] when `traffic_ready` is supplied.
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
        Self::new_with_traffic_readiness_name(
            scopes,
            service,
            errors,
            probes,
            deadlines,
            parallelism,
            traffic_ready.map(|sample| (Arc::from(TRAFFIC_READINESS_PROBE_NAME), sample)),
        )
    }

    /// Validate service/probe identities and nonempty readiness with an explicit caller-selected
    /// identity for the optional traffic-readiness gate.
    ///
    /// # Errors
    /// Returns a definition error for invalid or duplicate identities, missing readiness probes, or invalid deadlines.
    pub fn new_with_traffic_readiness_name(
        scopes: AvailabilityScopes<E, R>,
        service: impl Into<Arc<str>>,
        errors: impl Fn(AvailabilityError) -> E + Send + Sync + 'static,
        probes: Vec<Probe<E, R>>,
        deadlines: ProbeDeadlines,
        parallelism: NonZeroUsize,
        traffic_ready: Option<(Arc<str>, Effect<bool, E, R>)>,
    ) -> Result<Self, AvailabilityError> {
        let service = service.into();
        if service.is_empty() || service.chars().any(char::is_control) {
            return Err(AvailabilityError::Definition(
                "service/nonempty readiness".into(),
            ));
        }
        if let Some((name, _)) = &traffic_ready
            && (name.is_empty() || name.chars().any(char::is_control))
        {
            return Err(AvailabilityError::Definition("probe identity".into()));
        }
        let mut names = std::collections::BTreeSet::new();
        let (mut health, mut readiness, mut liveness) = (Vec::new(), Vec::new(), Vec::new());
        let mut first_probe_error: Option<&'static str> = None;
        let mut reserved_traffic = false;
        let traffic_name = traffic_ready.as_ref().map(|(name, _)| name.as_ref());
        for probe in probes {
            if probe.name.is_empty() || probe.name.chars().any(char::is_control) {
                first_probe_error.get_or_insert("probe identity");
            } else if !names.insert((probe.role as u8, probe.name.clone())) {
                first_probe_error.get_or_insert("duplicate probe identity");
            }
            if traffic_name == Some(probe.name.as_ref()) && probe.role == ProbeRole::Readiness {
                reserved_traffic = true;
            }
            let target = match probe.role {
                ProbeRole::Health => &mut health,
                ProbeRole::Readiness => &mut readiness,
                ProbeRole::Liveness => &mut liveness,
            };
            let index = target.len();
            target.push((index, probe));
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
        if let Some((name, sample)) = traffic_ready {
            let index = readiness.len();
            readiness.push((
                index,
                Probe {
                    name,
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
    pub fn with_prepared_output(mut self, output: OutputSlots) -> Self {
        self.prepared_output = Some(Ok(output));
        self
    }
    /// Select independent operational report and output ownership for the mounted aliases.
    pub fn with_prepared_workspace(mut self, workspace: PreparedAvailability<E>) -> Self {
        self.prepared_output = Some(workspace.output.try_clone());
        self.workspace = Some(Ok(workspace));
        self
    }
    /// Mount the six reference operational aliases using existing Server registration.
    ///
    /// # Errors
    /// Returns native Server route, method, registration, or memory failure while constructing the aliases.
    pub fn routes(&self) -> Result<effect_server::Router<E, R>, effect_server::ServerError>
    where
        R: HasClock + HasTaskSpawner + effect_server::HasRequest,
    {
        self.routes_at(AvailabilityPaths::standard())
    }
    /// Mount operational routes at explicit caller-selected paths using existing Server registration.
    ///
    /// # Errors
    /// Returns native Server route, method, registration, or memory failure while constructing the aliases.
    pub fn routes_at(
        &self,
        paths: AvailabilityPaths,
    ) -> Result<effect_server::Router<E, R>, effect_server::ServerError>
    where
        R: HasClock + HasTaskSpawner + effect_server::HasRequest,
    {
        let mut router = router! {}?;
        for (path, role) in paths.entries() {
            router = router! {
                source: router,
                get(path, registered! {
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
        let scopes = match &self.scopes {
            Ok(scopes) => scopes.value(),
            Err(error) => {
                return effect::effect_from_result! {
                    once;
                    result: Err((self.errors)(AvailabilityError::Memory(*error))),
                };
            }
        };
        effect_map! {
            storage: &scopes.storage,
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

    /// Build the concurrent probe execution Effect using prepared cohorts or shared concurrency.
    fn build_collection_program(
        &self,
        scopes: &AvailabilityScopes<E, R>,
        probes: IndexedProbeList<E, R>,
        shared_reports: ReportSignals,
    ) -> Result<Effect<(), CollectionFailure<E>, R>, MemoryError>
    where
        R: HasClock + HasTaskSpawner,
    {
        let collection_storage = scopes.collection_storage.try_clone()?;
        let observer = self.try_clone()?;
        if let Some(workspace) = &self.workspace {
            let workspace = workspace.as_ref().map_err(|error| *error)?;
            return Ok(workspace.cohorts.run(
                &scopes.collection_storage,
                probes.len(),
                self.parallelism,
                move |index| {
                    let Some((slot_index, probe)) = probes.get(index) else {
                        return effect_die! {
                            storage: &collection_storage,
                            defect: Defect::from(LibraryDefect::ParallelResultMissing),
                        };
                    };
                    let reports = match shared_reports.try_clone() {
                        Ok(reports) => reports,
                        Err(error) => {
                            return Effect::construction_refused(&collection_storage, error);
                        }
                    };
                    observer.observe_probe(*slot_index, probe, reports)
                },
            ));
        }
        Ok(effect_map! {
            storage: &scopes.collection_storage,
            program: effect_for_each_concurrent! {
                shared;
                storage: &scopes.collection_storage,
                execution: &scopes.collection_execution,
                concurrency: self.parallelism,
                values: probes,
                body: move |entry| {
                    let reports = match shared_reports.try_clone() {
                        Ok(reports) => reports,
                        Err(error) => {
                            return Effect::construction_refused(&collection_storage, error);
                        }
                    };
                    observer.observe_probe(entry.0, &entry.1, reports)
                },
            },
            map: |_| (),
        })
    }

    /// Run the selected probe cohort under the shared collection deadline and aggregate finite status.
    fn collect_report(&self, role: ProbeRole) -> Effect<CollectedReport, E, R>
    where
        R: HasClock + HasTaskSpawner,
    {
        let scopes = match &self.scopes {
            Ok(scopes) => scopes.value(),
            Err(error) => {
                return effect::effect_from_result! {
                    once;
                    result: Err((self.errors)(AvailabilityError::Memory(*error))),
                };
            }
        };
        let definition = self.clone();
        effect_future! {
            exit_with_context;
            storage: &scopes.storage,
            body: move |env: Arc<R>, context| {
                let definition = definition.clone();
                async move {
                    let scopes = match &definition.scopes {
                        Ok(scopes) => scopes.value(),
                        Err(error) => {
                            return Exit::Fail((definition.errors)(AvailabilityError::Memory(*error)));
                        }
                    };
                    let [health, readiness, liveness] = &definition.probes;
                    let selected = match role {
                        ProbeRole::Health => health,
                        ProbeRole::Readiness => readiness,
                        ProbeRole::Liveness => liveness,
                    };
                    let reports = match definition.reserve_reports(selected) {
                        Ok(reports) => reports,
                        Err(error) => {
                            return Exit::Fail((definition.errors)(AvailabilityError::Memory(error)));
                        }
                    };
                    let shared_reports = match reports.try_clone() {
                        Ok(reports) => reports,
                        Err(error) => {
                            return Exit::Fail((definition.errors)(AvailabilityError::Memory(error)));
                        }
                    };
                    let program = match definition.build_collection_program(
                        scopes,
                        selected.clone(),
                        shared_reports,
                    ) {
                        Ok(program) => program,
                        Err(error) => {
                            return Exit::Fail((definition.errors)(AvailabilityError::Memory(error)));
                        }
                    };
                    let errors = definition.errors.clone();
                    let collection = effect_timeout! {
                        storage: &scopes.collection_storage,
                        execution: &scopes.collection_execution,
                        program: program,
                        duration: definition.deadlines.overall,
                        on_timeout: move || {
                            CollectionFailure::Deadline(errors(AvailabilityError::CollectionDeadline))
                        },
                    };
                    match effect::effect! {
                        run_in_context;
                        context: context,
                        program: collection,
                        environment: env,
                    }
                    .await
                    {
                        Exit::Success(()) | Exit::Fail(CollectionFailure::Deadline(_)) => {}
                        Exit::Fail(error) => {
                            return Exit::Fail(error.into_error(&*definition.errors));
                        }
                        Exit::Die(defect) => return Exit::Die(defect),
                        Exit::Interrupted => return Exit::Interrupted,
                        Exit::FinalizationFailed(failure) => {
                            return Exit::<CollectedReport, _>::FinalizationFailed(failure)
                                .map_error(|error| error.into_error(&*definition.errors));
                        }
                    }
                    let (accepting_traffic, degraded) = reports.with(summarize_signals);
                    Exit::Success(CollectedReport {
                        service: definition.service.clone(),
                        role,
                        accepting_traffic,
                        degraded,
                        signals: reports,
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
        let workspace = workspace.as_ref().map_err(|error| *error)?;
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

    /// Classify one settled probe exit, recording its finite state or propagating terminal outcomes.
    fn record_probe_exit(
        exit: Exit<bool, ProbeFailure<E>>,
        index: usize,
        reports: &ReportSignals,
        errors: &Arc<dyn Fn(AvailabilityError) -> E + Send + Sync>,
    ) -> Exit<(), CollectionFailure<E>> {
        let state = match exit {
            Exit::Success(true) => SignalState::Available,
            Exit::Success(false) | Exit::Fail(ProbeFailure::Expected(_)) => {
                SignalState::Unavailable
            }
            Exit::Fail(ProbeFailure::Deadline(_)) => SignalState::TimedOut,
            Exit::Fail(ProbeFailure::Memory(error)) => {
                return Exit::Fail(CollectionFailure::Memory(error));
            }
            Exit::Die(defect) => return Exit::Die(defect),
            Exit::Interrupted => return Exit::Interrupted,
            Exit::FinalizationFailed(failure) => {
                let errors = errors.clone();
                return Exit::<(), _>::FinalizationFailed(failure).map_error(
                    move |error| match error {
                        ProbeFailure::Expected(error) => CollectionFailure::Domain(error),
                        ProbeFailure::Memory(error) => CollectionFailure::Memory(error),
                        ProbeFailure::Deadline(name) => CollectionFailure::Domain(errors(
                            AvailabilityError::ProbeDeadline(name.to_string()),
                        )),
                    },
                );
            }
        };
        reports.record(index, state);
        Exit::Success(())
    }

    /// Execute one probe under its per-probe deadline and record its indexed health state.
    fn observe_probe(
        &self,
        index: usize,
        probe: &Probe<E, R>,
        reports: ReportSignals,
    ) -> Effect<(), CollectionFailure<E>, R>
    where
        R: HasClock + HasTaskSpawner,
    {
        let scopes = match &self.scopes {
            Ok(scopes) => scopes.value(),
            Err(error) => {
                return effect::effect_from_result! {
                    once;
                    result: Err(CollectionFailure::Memory(*error)),
                };
            }
        };
        let sample = probe.sample.clone();
        let deadline_name = probe.name.clone();
        let errors = self.errors.clone();
        let inner = effect_future! {
            exit_with_context;
            storage: &scopes.probe_storage,
            body: move |env: Arc<R>, context| {
                let sample = sample.try_clone_recipe();
                async move {
                    let sample = match sample {
                        Ok(sample) => sample,
                        Err(error) => return Exit::Fail(ProbeFailure::Memory(error)),
                    };
                    effect::effect! {
                        run_in_context;
                        context: context,
                        program: sample,
                        environment: env,
                    }
                    .await
                    .map_error(ProbeFailure::Expected)
                }
            },
        };
        let timed = effect_timeout! {
            storage: &scopes.probe_storage,
            execution: &scopes.probe_execution,
            program: inner,
            duration: self.deadlines.per_probe,
            on_timeout: move || ProbeFailure::Deadline(deadline_name.clone()),
        };
        effect_future! {
            exit_with_context;
            storage: &scopes.collection_storage,
            body: move |env: Arc<R>, context| {
                let timed = timed.try_clone_recipe();
                let reports = reports.try_clone();
                let errors = errors.clone();
                async move {
                    let timed = match timed {
                        Ok(timed) => timed,
                        Err(error) => return Exit::Fail(CollectionFailure::Memory(error)),
                    };
                    let reports = match reports {
                        Ok(reports) => reports,
                        Err(error) => return Exit::Fail(CollectionFailure::Memory(error)),
                    };
                    let exit = effect::effect! {
                        run_in_context;
                        context: context,
                        program: timed,
                        environment: env,
                    }
                    .await;
                    Self::record_probe_exit(exit, index, &reports, &errors)
                }
            },
        }
    }

    /// Native finite reply uses a direct safe JSON writer. Only prepared identities,
    /// roles/states/booleans enter the response; no serde serialization of E occurs.
    pub fn reply(&self, role: ProbeRole) -> Effect<effect_server::Reply<E, R>, E, R>
    where
        R: HasClock + HasTaskSpawner,
    {
        let scopes = match &self.scopes {
            Ok(scopes) => scopes.value(),
            Err(error) => {
                return effect::effect_from_result! {
                    once;
                    result: Err((self.errors)(AvailabilityError::Memory(*error))),
                };
            }
        };
        let errors = self.errors.clone();
        let output = self.prepared_output.as_ref().map(|output| {
            output
                .as_ref()
                .map_err(|error| *error)
                .and_then(SlotPool::try_clone)
        });
        let collection = self.collect_report(role);
        effect_future! {
            exit_with_context;
            storage: &scopes.storage,
            body: move |env, context| {
                let errors = errors.clone();
                let output = output.as_ref().map(|pool| {
                    pool.as_ref()
                        .map_err(|error| *error)
                        .and_then(SlotPool::try_clone)
                });
                let collection = collection.try_clone_recipe();
                async move {
                    let collection = match collection {
                        Ok(collection) => collection,
                        Err(error) => return Exit::Fail(errors(AvailabilityError::Memory(error))),
                    };
                    let output = match output {
                        Some(Ok(pool)) => match pool.checkout() {
                            Ok(mut buffer) => {
                                buffer.clear();
                                ProbeOutput::Prepared { buffer, failure: None }
                            }
                            Err(error) => {
                                return Exit::Fail(errors(AvailabilityError::Memory(error)));
                            }
                        },
                        Some(Err(error)) => {
                            return Exit::Fail(errors(AvailabilityError::Memory(error)));
                        }
                        None => ProbeOutput::Ordinary(Vec::new()),
                    };
                    match effect::effect! {
                        run_in_context;
                        context: context,
                        program: collection,
                        environment: env,
                    }
                    .await
                    {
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
