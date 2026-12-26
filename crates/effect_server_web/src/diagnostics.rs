//! Supported process measurements and host-scoped latest-value diagnostics.
//!
//! POSIX resource usage is read through the application's blocking provider. CPU
//! durations are native process user/system times; peak resident bytes are labelled
//! as peak, not current working-set size. .NET-specific counters remain unavailable.

use crate::{
    effect_die, effect_finalizer, effect_future, effect_map, effect_map_error, effect_resource,
    effect_try_blocking, effect_try_sync, effect_using,
};
use effect::memory::{
    Bytes, FramePool, MemoryError, MetadataLock, PreparedMemory, RegionId, SharedSlot, SlotPool,
};
use effect::stream;
use effect::{
    AdmissionCapacity, Effect, EffectConstruction, Exit, HasBlockingExecutor, HasClock,
    HasTaskSpawner, OrdinarySubscriptionRef, PreparedSharedValuePool, PreparedWatchPool,
    PreparedWatchReceiver, ProviderAdmission, PubSubError, PubSubOverflow, Scope, SharedValue,
    Stream, SubscriptionRef, effect,
};
use std::alloc::Layout;
use std::num::NonZeroUsize;
use std::sync::Arc;
use std::time::{Duration, SystemTime};

/// A supported native measurement or a precisely documented unavailable family.
#[derive(Clone, Copy, Debug)]
#[must_use]
pub enum Measurement<A> {
    /// Actual supported process/provider observation with explicit units.
    Available(
        /// Value produced by the measurement source.
        A,
    ),
    /// This process runtime/provider does not expose the named family.
    Unavailable(
        /// Reason the measurement source could not report a value.
        UnavailableMeasurement,
    ),
}
/// Truthful missing-family reasons, never fabricated zero measurements.
#[derive(Clone, Copy, Debug)]
#[must_use]
pub enum UnavailableMeasurement {
    /// This is a .NET GC/thread-pool counter family, absent from native Rust.
    ManagedRuntimeSpecific,
    /// Native process API reports only peak residency, not current working set.
    CurrentWorkingSet,
    /// Selected OS/runtime does not support this POSIX measurement API.
    NativeProvider,
}
/// Finite safe process/provider diagnostic value. Application labels/views remain external.
#[derive(Clone, Copy, Debug)]
#[must_use]
pub struct RuntimeSnapshot {
    /// Native wall-clock acquisition instant; no monotonic-to-epoch conversion occurs.
    pub at: SystemTime,
    /// Actual native process identifier.
    pub process_id: u32,
    /// Accumulated native process CPU time, expressed as elapsed duration.
    pub cpu: Measurement<Duration>,
    /// Actual peak native resident bytes, with platform units converted explicitly.
    pub peak_resident_bytes: Measurement<u64>,
    /// Actual current working set if a selected provider supplies it.
    pub working_set_bytes: Measurement<u64>,
    /// Deliberately tracked Effect operations held through nested cleanup.
    pub active_operations: usize,
    /// Managed GC collection counts are explicitly unavailable in native Rust.
    pub gc_collections: Measurement<u64>,
    /// Managed thread-pool worker counters are explicitly unavailable in native Rust.
    pub managed_thread_pool: Measurement<u64>,
}
/// Source/clock/publication failures retain typed ownership without entering public views.
#[must_use]
pub enum DiagnosticsError<E: Send + 'static> {
    /// Application-selected sampler/source failed before an initial snapshot existed.
    Source(
        /// Error from the configured source.
        E,
    ),
    /// Core bounded publication/subscription state failed.
    Subscription(
        /// Error from publishing to or subscribing through the sampler.
        PubSubError,
    ),
    /// Selected operational workspace could not retain a diagnostic version or subscriber.
    Memory(
        /// Prepared memory refusal while retaining diagnostic state.
        MemoryError,
    ),
    /// Native process syscall or unit conversion failed.
    Native(
        /// Original native I/O error.
        std::io::Error,
    ),
    /// Invalid explicit interval/admission configuration.
    Definition,
}
/// Real tracked operation count using the existing core reservation owner.
#[must_use]
pub struct OperationTracker {
    /// Core active-operation counter; no second semaphore.
    owner: ProviderAdmission,
}
impl OperationTracker {
    /// Retain this operation owner before publishing another handle.
    ///
    /// # Errors
    /// Returns the actual memory refusal if operation admission ownership cannot be retained.
    pub fn try_clone(&self) -> Result<Self, effect::memory::MemoryError> {
        Ok(Self {
            owner: self.owner.try_clone()?,
        })
    }

    /// Construct the explicit tracked-operation capability; it imposes no admission
    /// quota because this handle measures operations rather than rejecting them.
    pub fn new() -> Self {
        Self {
            owner: ProviderAdmission::new(AdmissionCapacity::Unbounded),
        }
    }
    /// Count operations whose Effect lifetime/cleanup has not settled.
    #[must_use]
    pub fn current(&self) -> usize {
        self.owner.active()
    }
    /// Retain a reservation through the entire program and its ordered cleanup.
    pub fn track<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static>(
        &self,
        program: Effect<A, E, R>,
        on_error: impl Fn(effect::AdmissionError) -> E + Send + Sync + 'static,
    ) -> Effect<A, E, R> {
        let owner = match self.owner.try_clone() {
            Ok(owner) => owner,
            Err(error) => return effect::effect_die! { defect: effect::Defect::from(error), },
        };
        effect_using! {
            acquire: effect_try_sync! { body { owner.admit() }, on_error: on_error, },
            body: move |_permit| program.clone(),
        }
    }
    /// Register tracking in the real request/body scope for long-lived operations.
    pub fn scoped<E: Send + 'static, R: Send + Sync + 'static>(
        &self,
        scope: Scope<E>,
        on_error: impl Fn(effect::AdmissionError) -> E + Send + Sync + 'static,
    ) -> Effect<(), E, R> {
        let owner = match self.owner.try_clone() {
            Ok(owner) => owner,
            Err(error) => return effect::effect_die! { defect: effect::Defect::from(error), },
        };
        effect! {
        bind;
        program: effect_try_sync! { body: move || owner.admit(), on_error: on_error, },
        body: move |permit| {
                   let permit = MetadataLock::new(Some(permit));
                   effect_finalizer! {
                       release;
                       scope: scope,
                       release: move || {
                       let permit = permit.with(Option::take);
                           effect_resource! { release_sync; body: move || drop(permit) }
                       },
                   }
               },
        }
    }
}
impl Default for OperationTracker {
    /// Construct the same explicit measurement capability.
    fn default() -> Self {
        Self::new()
    }
}
/// Collect actual native process data on R's blocking provider. Timestamp comes
/// from the native observation clock, whose origin is `SystemTime`, not core Duration.
pub fn process<R: HasBlockingExecutor + Send + Sync + 'static>(
    tracker: OperationTracker,
) -> Effect<RuntimeSnapshot, std::io::Error, R> {
    effect_try_blocking! { body: move |_| native_process(&tracker), on_error: |error| error, }
}

/// Synchronously capture a [`RuntimeSnapshot`] of the current native OS process.
///
/// # Errors
/// Returns the native POSIX `getrusage` I/O failure if process resource observation fails.
pub fn snapshot_process(tracker: &OperationTracker) -> Result<RuntimeSnapshot, std::io::Error> {
    native_process(tracker)
}
/// Native POSIX getrusage observes the current process; unsafe pointers remain
/// confined to initialized libc storage and checked syscall acknowledgment.
#[cfg(unix)]
fn native_process(tracker: &OperationTracker) -> Result<RuntimeSnapshot, std::io::Error> {
    let mut usage = std::mem::MaybeUninit::<libc::rusage>::uninit();
    // SAFETY: getrusage writes the complete rusage structure on zero acknowledgment.
    let acknowledged = unsafe { libc::getrusage(libc::RUSAGE_SELF, usage.as_mut_ptr()) };
    if acknowledged != 0 {
        return Err(std::io::Error::last_os_error());
    }
    // SAFETY: the successful native call initialized every field read below.
    let usage = unsafe { usage.assume_init() };
    let duration = |value: libc::timeval| -> Result<Duration, std::io::Error> {
        let seconds = u64::try_from(value.tv_sec)
            .map_err(|_| std::io::Error::other("negative CPU seconds"))?;
        let microseconds = u32::try_from(value.tv_usec)
            .map_err(|_| std::io::Error::other("negative CPU microseconds"))?;
        // SI units, not an operational policy: one second has one million microseconds.
        if microseconds >= 1_000_000 {
            return Err(std::io::Error::other("invalid CPU microseconds"));
        }
        Ok(Duration::new(seconds, microseconds * 1_000))
    };
    let cpu = duration(usage.ru_utime)?
        .checked_add(duration(usage.ru_stime)?)
        .ok_or_else(|| std::io::Error::other("CPU duration overflow"))?;
    let resident = u64::try_from(usage.ru_maxrss)
        .map_err(|_| std::io::Error::other("negative resident measurement"))?;
    // Darwin getrusage reports bytes. Linux/BSD ru_maxrss reports kibibytes;
    // explicit 1024 conversion is the native measurement unit, not a quota.
    #[cfg(not(target_os = "macos"))]
    let resident = resident
        .checked_mul(1024)
        .ok_or_else(|| std::io::Error::other("resident byte conversion overflow"))?;
    Ok(RuntimeSnapshot {
        at: SystemTime::now(),
        process_id: std::process::id(),
        cpu: Measurement::Available(cpu),
        peak_resident_bytes: Measurement::Available(resident),
        working_set_bytes: Measurement::Unavailable(UnavailableMeasurement::CurrentWorkingSet),
        active_operations: tracker.current(),
        gc_collections: Measurement::Unavailable(UnavailableMeasurement::ManagedRuntimeSpecific),
        managed_thread_pool: Measurement::Unavailable(
            UnavailableMeasurement::ManagedRuntimeSpecific,
        ),
    })
}
/// Other selected OS providers still expose real identity/time/operation counts;
/// unsupported POSIX fields are honest unavailable values rather than fake zeros.
#[cfg(not(unix))]
fn native_process(tracker: &OperationTracker) -> Result<RuntimeSnapshot, std::io::Error> {
    Ok(RuntimeSnapshot {
        at: SystemTime::now(),
        process_id: std::process::id(),
        cpu: Measurement::Unavailable(UnavailableMeasurement::NativeProvider),
        peak_resident_bytes: Measurement::Unavailable(UnavailableMeasurement::NativeProvider),
        working_set_bytes: Measurement::Unavailable(UnavailableMeasurement::CurrentWorkingSet),
        active_operations: tracker.current(),
        gc_collections: Measurement::Unavailable(UnavailableMeasurement::ManagedRuntimeSpecific),
        managed_thread_pool: Measurement::Unavailable(
            UnavailableMeasurement::ManagedRuntimeSpecific,
        ),
    })
}
/// Last successful finite sample and protected typed source failure.
#[must_use]
pub struct RuntimeStatus<E: Send + 'static> {
    /// Last acknowledged sample/timestamp, retained inline inside the shared status owner.
    pub sample: RuntimeSnapshot,
    /// Protected source failure, never automatically serialized in public JSON/HTML.
    pub failure: Option<SharedValue<E>>,
}
impl<E: Send + 'static> RuntimeStatus<E> {
    /// Share sample/error owners without E Clone.
    ///
    /// # Errors
    /// Returns the actual memory refusal if the retained typed source failure cannot be shared.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            sample: self.sample,
            failure: self
                .failure
                .as_ref()
                .map(SharedValue::try_clone)
                .transpose()?,
        })
    }
}
/// Optional retained runtime-status publication; absence represents an uninitialized or closed source.
type RuntimePublication<E> = Option<effect::PubSubValue<RuntimeStatus<E>>>;
/// Prepared watch cursor over retained runtime-status publications.
type RuntimeReceiver<E> = PreparedWatchReceiver<RuntimePublication<E>>;

/// Independent latest-version and observer capacity for runtime diagnostics.
pub struct PreparedDiagnostics<E: Send + 'static> {
    /// Prepared latest-status publication and subscriber capacity.
    watch: PreparedWatchPool<RuntimePublication<E>>,
    /// Prepared frames owning immutable runtime status versions.
    status: FramePool<'static>,
    /// Prepared shared cells retaining sampler failures.
    errors: PreparedSharedValuePool<E>,
    /// Prepared independent reader-cursor slots.
    cursors: SlotPool<'static, CursorSlot<E>>,
}

impl<E: Send + 'static> PreparedDiagnostics<E> {
    /// Region layout for a host sampler, including one internal reader.
    ///
    /// # Errors
    /// Returns `MemoryError::NoSlot` for fewer than two versions, or layout/arithmetic refusal for report backing.
    pub fn storage_bytes(
        subscribers: NonZeroUsize,
        versions: NonZeroUsize,
    ) -> Result<Bytes, MemoryError> {
        if versions.get() < 2 {
            return Err(MemoryError::NoSlot);
        }
        let listeners = subscribers
            .get()
            .checked_add(1)
            .ok_or(MemoryError::ArithmeticOverflow)?;
        PreparedWatchPool::<RuntimePublication<E>>::storage_bytes(1, listeners, versions.get())?
            .checked_add(FramePool::storage_bytes(
                versions.get(),
                Layout::new::<RuntimeStatus<E>>(),
            )?)?
            .checked_add(PreparedSharedValuePool::<E>::storage_bytes(versions.get())?)?
            .checked_add(SlotPool::<CursorSlot<E>>::storage_bytes(listeners)?)
    }

    /// Provision version and observer banks before invoking the native source.
    ///
    /// # Errors
    /// Returns the actual version-count, layout, arithmetic, or regional allocation refusal while preparing reports.
    pub fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        subscribers: NonZeroUsize,
        versions: NonZeroUsize,
    ) -> Result<Self, MemoryError> {
        Self::storage_bytes(subscribers, versions)?;
        let listeners = subscribers
            .get()
            .checked_add(1)
            .ok_or(MemoryError::ArithmeticOverflow)?;
        Ok(Self {
            watch: PreparedWatchPool::prepare(memory, region, 1, listeners, versions.get())?,
            status: memory.frames(region, versions.get(), Layout::new::<RuntimeStatus<E>>())?,
            errors: PreparedSharedValuePool::prepare(memory, region, versions.get())?,
            cursors: memory.slots(region, listeners, |_| Ok(MetadataLock::new(None)))?,
        })
    }
}

/// Ordinary subscription source or prepared watch source with its retained cursor pool.
enum RuntimeSource<E: Send + 'static> {
    Ordinary(OrdinarySubscriptionRef<RuntimeStatus<E>>),
    Prepared {
        /// Retained live watch cursor over runtime-status publications.
        receiver: CursorOwner<E>,
        /// Prepared subscriber cursor slots retained without outer heap `Arc`.
        cursors: SlotPool<'static, CursorSlot<E>>,
    },
}
impl<E: Send + 'static> RuntimeSource<E> {
    /// Retain this exact runtime source or cursor without copying diagnostic payloads.
    fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(match self {
            Self::Ordinary(state) => Self::Ordinary(state.try_clone()?),
            Self::Prepared { receiver, cursors } => Self::Prepared {
                receiver: receiver.try_clone()?,
                cursors: cursors.try_clone()?,
            },
        })
    }
}

/// Host-scoped real sampler and latest-value bounded subscriptions.
#[must_use]
pub struct RuntimeSampler<E: Send + 'static> {
    /// Existing atomic snapshot/subscription owner.
    state: RuntimeSource<E>,
    /// Explicit elapsed collection period exposed to application renderers.
    pub interval: Duration,
}
impl<E: Send + 'static> RuntimeSampler<E> {
    /// Share one worker and bounded hub, preserving checked owner refusal.
    ///
    /// # Errors
    /// Returns the actual memory refusal if the selected diagnostics source cannot be retained.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            state: self.state.try_clone()?,
            interval: self.interval,
        })
    }
    /// Acquire an initial real sample, then own one periodic worker in the supplied
    /// scope. Latest-value eviction is the declared diagnostic subscription contract.
    /// The run must supply linked child cancellation storage for its clock worker.
    pub fn scoped<R: HasClock + HasTaskSpawner + Send + Sync + 'static>(
        construction: &EffectConstruction<R, DiagnosticsError<E>>,
        scope: Scope<DiagnosticsError<E>>,
        interval: Duration,
        subscription_capacity: NonZeroUsize,
        source: impl Fn() -> Effect<RuntimeSnapshot, E, R> + Send + Sync + 'static,
    ) -> Effect<Self, DiagnosticsError<E>, R> {
        if interval.is_zero() {
            return effect_try_sync! {
                storage: construction,
                body: || Err(DiagnosticsError::Definition),
                on_error: ::core::convert::identity,
            };
        }
        let (source, selected) = match construction
            .capture(source)
            .and_then(|source| construction.try_clone().map(|selected| (source, selected)))
        {
            Ok(owners) => owners,
            Err(error) => return Effect::construction_refused(construction, error),
        };
        let sleep = effect! { sleep; storage: construction, duration: interval, };
        effect! {
                    let storage = selected.try_clone().map_err(DiagnosticsError::Memory);
                    let sleep = sleep.try_clone_recipe().map_err(DiagnosticsError::Memory);
                    let source = source.try_clone().map_err(DiagnosticsError::Memory);
                    let scope = scope.try_clone().map_err(DiagnosticsError::Memory);
                    let storage = effect::effect_from_result! { once; result: storage, }?;
                    let sleep = effect::effect_from_result! { once; result: sleep, }?;
                    let source = effect::effect_from_result! { once; result: source, }?;
                    let scope = effect::effect_from_result! { once; result: scope, }?;
                    let initial_source = effect::effect_from_result! { once; result: source.try_clone().map_err(DiagnosticsError::Memory), }?;
                    let sample = effect_future! {
                        exit_with_context;
                        storage: &storage,
                        body: move |env: Arc<R>, context| {
                            let source = initial_source.try_clone();
                            async move {
                                let source = match source {
                                    Ok(source) => source,
                                    Err(error) => return Exit::Fail(DiagnosticsError::Memory(error)),
                                };
                                effect::effect! {
                                    run_in_context;
                                    context: context,
                                    program: (source.value())(),
                                    environment: env,
                                }.await.map_error(DiagnosticsError::Source)
                            }
                        },
                    }?;
                    let state = OrdinarySubscriptionRef::new(
                        RuntimeStatus {
                            sample,
                            failure: None,
                        },
                        subscription_capacity,
                        PubSubOverflow::DropOldest,
                    );
                    let sampler_state = state.try_clone().map_err(DiagnosticsError::Memory);
                    let worker_state = state.try_clone().map_err(DiagnosticsError::Memory);
                    let sampler_state = effect::effect_from_result! { once; result: sampler_state, }?;
                    let sampler = Self { state: RuntimeSource::Ordinary(sampler_state), interval };
                    let worker_state = effect::effect_from_result! { once; result: worker_state, }?;
                    let worker = Self::ordinary_worker(&storage, worker_state.into_subscription_ref(), sleep, source);
                    let state = state.into_subscription_ref();
                    effect_finalizer! {
        scope: scope, body: effect_map! { program: effect_map_error! { program: effect! { watch_shutdown; source: state, mode: effect::PubSubShutdown::Discard, }, map: DiagnosticsError::Subscription, }, map: |_| (), },
        }?;
                    effect::effect_scope! {
                        fork;
                        scope: scope,
                        program: worker,
                        on_capacity: DiagnosticsError::Memory,
                    }?;
                    sampler
                }
    }
    /// Refresh the ordinary runtime source using the selected sampler and clock policy.
    fn ordinary_worker<R, F>(
        storage: &EffectConstruction<R, DiagnosticsError<E>>,
        worker_state: SubscriptionRef<RuntimeStatus<E>>,
        sleep: Effect<(), DiagnosticsError<E>, R>,
        source: effect::memory::SharedFrameValue<F>,
    ) -> Effect<(), DiagnosticsError<E>, R>
    where
        R: HasClock + HasTaskSpawner + Send + Sync + 'static,
        F: Fn() -> Effect<RuntimeSnapshot, E, R> + Send + Sync + 'static,
    {
        effect_future! {
            exit_with_context;
            storage: storage,
            body: move |env: Arc<R>, context| {
            let owners = (|| Ok::<_, MemoryError>((
                worker_state.try_clone()?,
                sleep.try_clone_recipe()?,
                source.try_clone()?,
            )))();
            async move {
                let (state, sleep, source) = match owners {
                    Ok(owners) => owners,
                    Err(error) => return Exit::Fail(DiagnosticsError::Memory(error)),
                };
                loop {
                    let timer = match sleep.try_clone_recipe() {
                        Ok(timer) => timer,
                        Err(error) => return Exit::Fail(DiagnosticsError::Memory(error)),
                    };
                    let elapsed = effect::effect! {
                        run_in_context;
                        context: context,
                        program: timer,
                        environment: env.clone(),
                    }.await;
                    if !matches!(elapsed, Exit::Success(())) {
                        return elapsed;
                    }
                    let observed = effect::effect! {
                        run_in_context;
                        context: context,
                        program: (source.value())(),
                        environment: env.clone(),
                    }.await;
                    let status = match observed {
                        Exit::Success(sample) => RuntimeStatus {
                            sample,
                            failure: None,
                        },
                        Exit::Fail(error) => {
                            let old = match effect::effect! {
                                run_in_context;
                                context: context,
                                program: effect! { watch_read; source: state, },
                                environment: env.clone(),
                            }
                                .await
                            {
                                Exit::Success(old) => old,
                                failure @ (Exit::Fail(_)
                                | Exit::Die(_)
                                | Exit::Interrupted
                                | Exit::FinalizationFailed(_)) => {
                                    return discard_value(
                                        failure.map_error(DiagnosticsError::Subscription),
                                    );
                                }
                            };
                            RuntimeStatus {
                                sample: old.sample,
                                failure: Some(SharedValue::new(error)),
                            }
                        }
                        failure @ (Exit::Die(_)
                        | Exit::Interrupted
                        | Exit::FinalizationFailed(_)) => {
                            return discard_value(
                                failure.map_error(DiagnosticsError::Source),
                            );
                        }
                    };
                    let published = effect::effect! {
                        run_in_context;
                        context: context,
                        program: effect_map_error! {
                                program: effect! { watch_set; source: state, value: status, }, map: DiagnosticsError::Subscription, },
                        environment: env.clone(),
                    }
                        .await;
                    if !matches!(published, Exit::Success(_)) {
                        return discard_value(published);
                    }
                }
            }
        }, }
    }

    /// Acquire a latest-value sampler with independent physical publication slots.
    /// The run must supply linked child cancellation storage for its clock worker.
    pub fn scoped_prepared<R: HasClock + HasTaskSpawner + Send + Sync + 'static>(
        construction: &EffectConstruction<R, DiagnosticsError<E>>,
        scope: Scope<DiagnosticsError<E>>,
        interval: Duration,
        storage: Arc<PreparedDiagnostics<E>>,
        source: impl Fn() -> Effect<RuntimeSnapshot, E, R> + Send + Sync + 'static,
    ) -> Effect<Self, DiagnosticsError<E>, R> {
        if interval.is_zero() {
            return effect_try_sync! {
                storage: construction,
                body: || Err(DiagnosticsError::Definition),
                on_error: ::core::convert::identity,
            };
        }
        let (source, selected) = match construction
            .capture(source)
            .and_then(|source| construction.try_clone().map(|selected| (source, selected)))
        {
            Ok(owners) => owners,
            Err(error) => return Effect::construction_refused(construction, error),
        };
        let sleep = effect! { sleep; storage: construction, duration: interval, };
        effect_future! {
            exit_with_context;
            storage: construction,
            body: move |env: Arc<R>, context| {
                let storage = storage.clone();
                let owners = (|| Ok::<_, MemoryError>((
                    scope.try_clone()?,
                    source.try_clone()?,
                    selected.try_clone()?,
                    sleep.try_clone_recipe()?,
                )))();
                async move {
                    let (scope, source, selected, sleep) = match owners {
                        Ok(owners) => owners,
                        Err(error) => return Exit::Fail(DiagnosticsError::Memory(error)),
                    };
                    let (sender, receiver) = match storage.watch.try_watch(None) {
                        Ok(state) => state,
                        Err((error, _)) => return Exit::Fail(DiagnosticsError::Memory(error)),
                    };
                    let retained_reader = match storage.cursors.checkout() {
                        Ok(reader) => reader,
                        Err(error) => return Exit::Fail(DiagnosticsError::Memory(error)),
                    };
                    let publication = match sender.reserve_publication() {
                        Ok(publication) => publication,
                        Err(error) => return Exit::Fail(DiagnosticsError::Memory(error)),
                    };
                    let status = match storage.status.reserve::<RuntimeStatus<E>>() {
                        Ok(status) => status,
                        Err(error) => return Exit::Fail(DiagnosticsError::Memory(error)),
                    };
                    let cursors = match storage.cursors.try_clone() {
                        Ok(cursors) => cursors,
                        Err(error) => return Exit::Fail(DiagnosticsError::Memory(error)),
                    };
                    let sample = match effect::effect! {
                        run_in_context;
                        context: context,
                        program: (source.value())(),
                        environment: env.clone(),
                    }.await.into_failure() {
                        Ok(sample) => sample,
                        Err(failure) => return failure.map_error(DiagnosticsError::Source),
                    };
                    publication.publish(Some(effect::PubSubValue::from_prepared_owner(
                        status.initialize_shared(RuntimeStatus { sample, failure: None }),
                    )));
                    let worker = Self::prepared_worker(
                        &selected, storage, sample, sender, source, sleep,
                    );
                    match effect::effect! {
                        run_in_context;
                        context: context,
                        program: effect::effect_scope! {
                            fork;
                            scope: scope,
                            program: worker,
                            on_capacity: DiagnosticsError::Memory,
                        },
                        environment: env,
                    }.await.into_failure() {
                        Ok(_) => {
                            let previous = retained_reader.with(|slot| slot.replace(PreparedCursor { first: false, receiver }));
                            drop(previous);
                            let receiver = CursorOwner(Some(retained_reader.share()));
                            Exit::Success(Self {
                                state: RuntimeSource::Prepared { receiver, cursors },
                                interval,
                            })
                        },
                        Err(failure) => failure,
                    }
                }
            },
        }
    }

    /// Refresh the prepared runtime source using admitted status/error publication storage.
    fn prepared_worker<R, F>(
        selected: &EffectConstruction<R, DiagnosticsError<E>>,
        worker_storage: Arc<PreparedDiagnostics<E>>,
        sample: RuntimeSnapshot,
        sender: effect::PreparedWatchSender<RuntimePublication<E>>,
        source: effect::memory::SharedFrameValue<F>,
        sleep: Effect<(), DiagnosticsError<E>, R>,
    ) -> Effect<(), DiagnosticsError<E>, R>
    where
        R: HasClock + HasTaskSpawner + Send + Sync + 'static,
        F: Fn() -> Effect<RuntimeSnapshot, E, R> + Send + Sync + 'static,
    {
        effect_future! {
            exit_with_context;
            storage: selected,
            body: move |env: Arc<R>, context| {
                let storage = worker_storage.clone();
                let mut sample = sample;
                let owners = (|| Ok::<_, MemoryError>((
                    sender.try_clone()?,
                    source.try_clone()?,
                    sleep.try_clone_recipe()?,
                )))();
                async move {
                    let (sender, source, sleep) = match owners {
                        Ok(owners) => owners,
                        Err(error) => return Exit::Fail(DiagnosticsError::Memory(error)),
                    };
                    loop {
                        let timer = match sleep.try_clone_recipe() {
                            Ok(timer) => timer,
                            Err(error) => return Exit::Fail(DiagnosticsError::Memory(error)),
                        };
                        let elapsed = effect::effect! {
                            run_in_context;
                            context: context,
                            program: timer,
                            environment: env.clone(),
                        }.await;
                        if !matches!(elapsed, Exit::Success(())) {
                            return elapsed;
                        }
                        let publication = match sender.reserve_publication() {
                            Ok(publication) => publication,
                            Err(error) => return Exit::Fail(DiagnosticsError::Memory(error)),
                        };
                        let status = match storage.status.reserve::<RuntimeStatus<E>>() {
                            Ok(status) => status,
                            Err(error) => return Exit::Fail(DiagnosticsError::Memory(error)),
                        };
                        let shared_error = match storage.errors.reserve() {
                            Ok(shared_error) => shared_error,
                            Err(error) => return Exit::Fail(DiagnosticsError::Memory(error)),
                        };
                        let failure = match effect::effect! {
                            run_in_context;
                            context: context,
                            program: (source.value())(),
                            environment: env.clone(),
                        }.await {
                            Exit::Success(next) => { sample = next; None },
                            Exit::Fail(error) => Some(shared_error.publish(error)),
                            failure @ (Exit::Die(_) | Exit::Interrupted | Exit::FinalizationFailed(_)) => {
                                return discard_value(failure.map_error(DiagnosticsError::Source));
                            }
                        };
                        publication.publish(Some(effect::PubSubValue::from_prepared_owner(
                            status.initialize_shared(RuntimeStatus { sample, failure }),
                        )));
                    }
                }
            },
        }
    }

    /// Read the same latest immutable status used by initial views and subscriptions.
    pub fn status<R: Send + Sync + 'static>(
        &self,
        storage: &EffectConstruction<R, DiagnosticsError<E>>,
    ) -> Effect<effect::PubSubValue<RuntimeStatus<E>>, DiagnosticsError<E>, R> {
        match &self.state {
            RuntimeSource::Ordinary(state) => {
                effect_map_error! { program: effect! { watch_read; source: state, }, map: DiagnosticsError::Subscription, }
            }
            RuntimeSource::Prepared { receiver, .. } => {
                let state = receiver.try_clone();
                effect_try_sync! {
                    storage: storage,
                    body: move || {
                        let view = state.as_ref().map_err(|error| *error)?
                            .with_receiver(RuntimeReceiver::borrow_and_update)?;
                        publication(view)
                    },
                    on_error: DiagnosticsError::Memory,
                }
            }
        }
    }
    /// Existing core stream pins an atomic current sample, then bounded changes.
    /// Lag/backpressure/termination follow the selected core subscription owner.
    #[must_use]
    pub fn changes<R: Send + Sync + 'static>(
        &self,
        storage: &EffectConstruction<R, DiagnosticsError<E>>,
    ) -> Stream<effect::PubSubValue<RuntimeStatus<E>>, DiagnosticsError<E>, R> {
        self.changes_with(storage, |error| error)
    }
    /// Map publication errors at the explicit domain boundary while preserving the
    /// same core atomic snapshot/subscription resource and native request scope.
    pub fn changes_with<F: Send + 'static, R: Send + Sync + 'static>(
        &self,
        storage: &EffectConstruction<R, F>,
        inject: impl Fn(DiagnosticsError<E>) -> F + Send + Sync + 'static,
    ) -> Stream<effect::PubSubValue<RuntimeStatus<E>>, F, R> {
        let state = match &self.state {
            RuntimeSource::Ordinary(state) => state,
            RuntimeSource::Prepared { receiver, cursors } => {
                return prepared_changes(
                    storage,
                    receiver.try_clone(),
                    cursors.try_clone(),
                    inject,
                );
            }
        };
        let inject = Arc::new(inject);
        let acquire_inject = inject.clone();
        let pull_inject = inject.clone();
        let release_inject = inject;
        stream! {
            pull: effect_map! {
                program: effect_map_error! {
                program: effect! { watch_subscribe; source: state, }, map: move |error| acquire_inject(DiagnosticsError::Subscription(error)), }, map: |snapshot| Cursor {
                    initial: MetadataLock::new(Some(snapshot.value)),
                    subscription: snapshot.subscription,
                }, },
            read: move |resource| {
                let inject = pull_inject.clone();
                match resource.with(|cursor| {
                    cursor.initial.with(Option::take).map_or_else(
                        || effect_map_error! {
                            program: effect! { subscription_pull_chunk; source: cursor.subscription, }, map: move |error| inject(DiagnosticsError::Subscription(error)),
                        },
                        |initial| effect::effect_from_result! { once; result: Ok(effect::Chunk::One(initial)), },
                    )
                }) {
                    Ok(pull) => pull,
                    Err(defect) => effect_die! { defect: defect, },
                }
            },
            release: move |cursor| {
                let inject = release_inject.clone();
                effect_map! {
                    program: effect_map_error! {
                    program: effect! { subscription_unsubscribe; source: cursor.subscription, }, map: move |error| inject(DiagnosticsError::Subscription(error)), }, map: |_| (), }
            },
        }
    }
}

/// Discard a settled success value while retaining every owned error, defect,
/// interruption and ordered finalization failure from the original worker outcome.
fn discard_value<A, E>(exit: Exit<A, E>) -> Exit<(), E> {
    match exit {
        Exit::Success(_) => Exit::Success(()),
        Exit::Fail(error) => Exit::Fail(error),
        Exit::Die(defect) => Exit::Die(defect),
        Exit::Interrupted => Exit::Interrupted,
        Exit::FinalizationFailed(failure) => Exit::FinalizationFailed(failure),
    }
}

/// One owned subscription cursor with its atomic initial snapshot. The existing
/// core hub supplies later chunks, lag errors, capacity and close acknowledgment.
struct Cursor<E: Send + 'static> {
    /// Initial current value consumed exactly once before subsequent publications.
    initial: MetadataLock<Option<effect::PubSubValue<RuntimeStatus<E>>>>,
    /// Core bounded subscription retained by the request/body scope.
    subscription: effect::Subscription<RuntimeStatus<E>>,
}

/// Advance the receiver to the current version and retain its runtime-status publication.
fn latest<E: Send + 'static>(
    receiver: &mut RuntimeReceiver<E>,
) -> Result<effect::PubSubValue<RuntimeStatus<E>>, MemoryError> {
    publication(receiver.borrow_and_update()?)
}

/// Require a live watch view and value before retaining the published status; absence becomes Closed.
fn publication<E: Send + 'static>(
    view: Option<effect::PreparedWatchView<RuntimePublication<E>>>,
) -> Result<effect::PubSubValue<RuntimeStatus<E>>, MemoryError> {
    let view = view.ok_or(MemoryError::Closed)?;
    let value = view.borrow().ok_or(MemoryError::Closed)?;
    value
        .get()
        .and_then(Option::as_ref)
        .ok_or(MemoryError::Closed)?
        .try_clone()
}

/// Prepared subscriber cursor with one initial-current-value emission flag.
struct PreparedCursor<E: Send + 'static> {
    /// Whether this cursor must emit its current initial snapshot before waiting for changes.
    first: bool,
    /// Retained live watch cursor over runtime-status publications.
    receiver: RuntimeReceiver<E>,
}

/// Metadata-protected optional live prepared runtime cursor.
type CursorSlot<E> = MetadataLock<Option<PreparedCursor<E>>>;

/// Shared cursor slot cleared only when its final subscriber owner retires.
struct CursorOwner<E: Send + 'static>(Option<SharedSlot<'static, CursorSlot<E>>>);
impl<E: Send + 'static> CursorOwner<E> {
    /// Retain this exact runtime source or cursor without copying diagnostic payloads.
    fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self(Some(self.shared()?.try_clone()?)))
    }
    /// Access the live receiver under the cursor slot's short metadata gate.
    fn with_receiver<T>(
        &self,
        read: impl FnOnce(&mut RuntimeReceiver<E>) -> Result<T, MemoryError>,
    ) -> Result<T, MemoryError> {
        self.shared()?.with(|slot| {
            let cursor = slot.as_mut().ok_or(MemoryError::Closed)?;
            read(&mut cursor.receiver)
        })
    }

    /// Borrow the retained cursor slot or return Closed after owner retirement.
    fn shared(&self) -> Result<&SharedSlot<'static, CursorSlot<E>>, MemoryError> {
        self.0.as_ref().ok_or(MemoryError::Closed)
    }
}
impl<E: Send + 'static> Drop for CursorOwner<E> {
    /// Remove the cursor value on its final shared owner before its prepared slot is reused.
    fn drop(&mut self) {
        if let Some(slot) = self.0.take().and_then(SharedSlot::into_last) {
            drop(slot.with(Option::take));
        }
    }
}

/// Acquire an independent prepared watch cursor within the stream scope and emit retained status changes.
fn prepared_changes<E: Send + 'static, F: Send + 'static, R: Send + Sync + 'static>(
    storage: &EffectConstruction<R, F>,
    root: Result<CursorOwner<E>, MemoryError>,
    cursors: Result<SlotPool<'static, CursorSlot<E>>, MemoryError>,
    inject: impl Fn(DiagnosticsError<E>) -> F + Send + Sync + 'static,
) -> Stream<effect::PubSubValue<RuntimeStatus<E>>, F, R> {
    let (inject, acquire_inject, read_storage, error_storage, release_storage) = match (|| {
        let inject = storage.capture(inject)?;
        Ok::<_, MemoryError>((
            inject.try_clone()?,
            inject,
            storage.try_clone()?,
            storage.try_clone()?,
            storage.try_clone()?,
        ))
    })() {
        Ok(owners) => owners,
        Err(error) => {
            let refused_acquire = Effect::construction_refused(storage, error);
            let refused_read = Effect::construction_refused(storage, error);
            let refused_release = Effect::construction_refused(storage, error);
            return stream! {
                pull: refused_acquire,
                read: move |_| refused_read.clone(),
                release: move |_: CursorOwner<E>| refused_release.clone(),
            };
        }
    };
    let acquire = effect_try_sync! {
        storage: storage,
        body: move || {
            let root = root.as_ref().map_err(|error| *error)?;
            let cursors = cursors.as_ref().map_err(|error| *error)?;
            let slot = cursors.checkout()?;
            let receiver = root.with_receiver(|receiver| receiver.try_clone())?;
            let previous = slot.with(|slot| slot.replace(PreparedCursor { first: true, receiver }));
            drop(previous);
            Ok(CursorOwner(Some(slot.share())))
        },
        on_error: move |error| (acquire_inject.value())(DiagnosticsError::Memory(error)),
    };
    stream! {
        pull: acquire,
        read: move |resource| {
            let state = match resource.with(CursorOwner::try_clone) {
                Ok(state) => state,
                Err(defect) => return effect_die! { storage: &read_storage, defect: defect, },
            };
            let (read_inject, capacity_storage) = match (|| {
                Ok::<_, MemoryError>((inject.try_clone()?, error_storage.try_clone()?))
            })() {
                Ok(owners) => owners,
                Err(error) => return Effect::construction_refused(&read_storage, error),
            };
            effect_future! {
                exit_with_context;
                storage: &read_storage,
                body: move |_, _| {
                    let state = state
                        .as_ref()
                        .map_err(|error| *error)
                        .and_then(CursorOwner::try_clone);
                    let inject = read_inject.try_clone();
                    let capacity = capacity_storage.try_clone();
                    next_prepared_change(state, inject, capacity)
                },
            }
        },
        release: move |_cursor| crate::effect_sync! { storage: &release_storage, body { () }, },
    }
}

/// Wait for the next published prepared diagnostic status or emit the initial current snapshot.
async fn next_prepared_change<E, F, R, I>(
    state: Result<CursorOwner<E>, MemoryError>,
    inject: Result<effect::memory::SharedFrameValue<I>, MemoryError>,
    capacity: Result<EffectConstruction<R, F>, MemoryError>,
) -> Exit<effect::Chunk<effect::PubSubValue<RuntimeStatus<E>>>, F>
where
    E: Send + 'static,
    F: Send + 'static,
    R: Send + Sync + 'static,
    I: Fn(DiagnosticsError<E>) -> F + Send + Sync + 'static,
{
    let inject = match inject {
        Ok(inject) => inject,
        Err(error) => {
            return match capacity {
                Ok(storage) => Exit::Fail(storage.capacity_error(error)),
                Err(capacity_error) => Exit::Die(effect::Defect::from(capacity_error)),
            };
        }
    };
    let state = match state {
        Ok(state) => state,
        Err(error) => return Exit::Fail((inject.value())(DiagnosticsError::Memory(error))),
    };
    let shared = match state.shared() {
        Ok(shared) => shared,
        Err(error) => return Exit::Fail((inject.value())(DiagnosticsError::Memory(error))),
    };
    let Some(cursor) = shared.with(Option::take) else {
        return Exit::Fail((inject.value())(DiagnosticsError::Memory(
            MemoryError::Busy,
        )));
    };
    let mut cursor = std::mem::DropGuard::new(cursor, |cursor| {
        let previous = shared.with(|slot| slot.replace(cursor));
        drop(previous);
    });
    if !cursor.first && cursor.receiver.changed().await.is_err() {
        return Exit::Success(effect::Chunk::End);
    }
    cursor.first = false;
    match latest(&mut cursor.receiver) {
        Ok(value) => Exit::Success(effect::Chunk::One(value)),
        Err(error) => Exit::Fail((inject.value())(DiagnosticsError::Memory(error))),
    }
}
