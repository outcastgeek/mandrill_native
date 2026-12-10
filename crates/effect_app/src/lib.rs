//! An executable example that composes asynchronous, CPU, and blocking work.
//!
//! [`AppConfig`] requires explicit worker counts, admission capacities, file
//! paths, retry policy, and telemetry bounds. [`LiveApp::new`] constructs the
//! providers and shared [`AppEnv`]; [`application`] describes the work without
//! executing it. The environment supplies Tokio tasks and blocking work, Rayon
//! CPU execution, and logging/tracing in one `R`. The final [`Exit`] is rendered
//! by [`describe`], preserving the distinction between expected errors,
//! defects, interruption, and cleanup failure.
//!
//! [`LiveApp::runtime`] drives execution with the providers in [`LiveApp::env`].
//! [`AppConfig::files`] selects the input, staging, and final output paths.

use effect::span;
/// Finite input staging, bounded JSON decoding, and retained sample storage.
mod input_memory;
/// Application construction and execution under explicit managed data and program memory policies.
mod managed;
/// Native runtime boundary exposed by the example application.
pub mod native;
/// Bounded output and diagnostic text formatting backed by application memory.
mod output_memory;
use effect::{
    AdmissionCapacity, CacheAdmission, CacheCapacity, CacheOptions, CachePolicy, CacheTtl,
    Cancellation, Console, DiagnosticCapacity, DiagnosticOverflow, Diagnostics, Effect,
    EffectEnvironment, Exit, HasCpuExecutor, LogLevel, Logger, Scope, SharedValue, SpanId,
    StandardConsole, Tracer, cache, effect, effect_retry, effect_scope, effect_try_blocking,
    effect_try_cpu, effect_try_future, effect_try_sync, service,
};
use effect_rayon::RayonCpu;
use effect_tokio::{TokioBlocking, TokioClock, TokioProviders, TokioTasks};
pub use input_memory::InputLoadError;
pub use managed::{
    AppMemoryLimits, AppMemoryMode, AppProgramMemory, AppProgramMemoryError, ManagedAppEnv,
    ManagedAppError, ManagedLiveApp, ManagedStartupError, managed_application,
};
pub use output_memory::{OutputBytes, OutputMemoryError};
use rayon::prelude::{ParallelIterator, ParallelSlice};
use serde::Deserialize;
use std::fmt;
use std::fs::File;
use std::io::Write;
use std::num::NonZeroUsize;
use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;

#[derive(Debug)]
/// Application failures retain I/O, JSON, arithmetic, and resource causes.
pub enum AppError {
    /// Filesystem or stream I/O failed. Carries the original error.
    Io(#[doc = "Original typed cause retained for this failure."] std::io::Error),
    /// The input contains invalid JSON syntax.
    JsonSyntax(#[doc = "Original typed cause retained for this failure."] serde_json::Error),
    /// The JSON document could not be decoded as application input.
    Document(#[doc = "Original typed cause retained for this failure."] serde_json::Error),
    /// The input contains no samples to process.
    EmptySamples,
    /// Sample arithmetic exceeded its supported range.
    ArithmeticOverflow,
    /// Resource acquisition, use, or release failed.
    Resource(#[doc = "Original typed cause retained for this failure."] effect::Defect),
    /// Explicit caller construction or execution storage refused admission.
    Memory(#[doc = "Original typed cause retained for this failure."] effect::memory::MemoryError),
}
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
/// Input document containing the samples processed by this application.
pub struct Input {
    /// Samples read from the input document. Type: `Vec<i64>`.
    pub samples: Vec<i64>,
}
/// Paths for the input, final output, and staging output files.
pub struct Files {
    /// Path to the input document. Type: `PathBuf`.
    pub input: PathBuf,
    /// Path to the final output document. Type: `PathBuf`.
    pub output: PathBuf,
    /// Path used while writing output before it is finalized. Type: `PathBuf`.
    pub staging: PathBuf,
}
/// Explicit worker, admission, telemetry, cache, retry, and file policies.
pub struct AppConfig {
    /// Input, final output, and staging paths. Type: `Files`.
    pub files: Files,
    /// Number of asynchronous runtime workers. Type: `NonZeroUsize`.
    pub async_workers: NonZeroUsize,
    /// Number of Rayon CPU workers. Type: `NonZeroUsize`.
    pub cpu_workers: NonZeroUsize,
    /// Maximum number of Tokio blocking workers. Type: `NonZeroUsize`.
    pub blocking_workers: NonZeroUsize,
    /// Maximum admitted asynchronous tasks. Type: `NonZeroUsize`.
    pub task_admission: NonZeroUsize,
    /// Maximum admitted CPU jobs. Type: `NonZeroUsize`.
    pub cpu_admission: NonZeroUsize,
    /// Maximum admitted blocking jobs. Type: `NonZeroUsize`.
    pub blocking_admission: NonZeroUsize,
    /// The capacity allocated to telemetry. Type: `NonZeroUsize`.
    pub telemetry_capacity: NonZeroUsize,
    /// Behavior when diagnostic capacity is exhausted. Type: `DiagnosticOverflow`.
    pub diagnostic_overflow: DiagnosticOverflow,
    /// The capacity allocated to metadata. Type: `NonZeroUsize`.
    pub metadata_capacity: NonZeroUsize,
    /// Time to retain cached metadata. Type: `Duration`.
    pub metadata_ttl: Duration,
    /// Number of retries after an initial attempt. Type: `usize`.
    pub retries: usize,
    /// Delay between retry attempts. Type: `Duration`.
    pub retry_delay: Duration,
    /// Minimum application log level. Type: `LogLevel`.
    pub log_level: LogLevel,
}
/// Application environment selecting Tokio tasks, Rayon CPU work, and Tokio
/// blocking work together.
///
/// These concrete providers use static trait dispatch;
/// a vtable is involved only when an application selects a trait object.
#[derive(EffectEnvironment)]
#[effect_environment(
    cancellation = cancellation,
    task_spawner(provider = TokioTasks, get = tasks),
    cpu_executor(provider = RayonCpu, get = cpu),
    blocking_executor(provider = TokioBlocking, get = blocking),
    clock(provider = TokioClock, get = clock),
    logger = logger,
    tracer = tracer,
)]
/// Application capabilities and configuration retained for the full lifetime of an Effect run.
pub struct AppEnv {
    /// Caller-selected whole-program memory, when this service uses a bounded root.
    program: Option<AppProgramMemory>,
    /// The token that requests cancellation. Type: `Cancellation`.
    pub cancellation: Cancellation,
    /// Tokio task spawning capability. Type: `TokioTasks`.
    pub tasks: TokioTasks,
    /// Rayon CPU execution capability. Type: `RayonCpu`.
    pub cpu: RayonCpu,
    /// Tokio blocking execution capability. Type: `TokioBlocking`.
    pub blocking: TokioBlocking,
    /// Clock and scheduling capability. Type: `TokioClock`.
    pub clock: TokioClock,
    /// Application logging capability. Type: `Logger`.
    pub logger: Logger,
    /// Application tracing capability. Type: `Tracer`.
    pub tracer: Tracer,
    /// Shared file paths for application effects. Type: `Arc<Files>`.
    pub files: FilesOwner,
    /// Number of retries after an initial attempt. Type: `usize`.
    pub retries: usize,
    /// Delay between retry attempts. Type: `Duration`.
    pub retry_delay: Duration,
    /// The capacity allocated to metadata. Type: `NonZeroUsize`.
    pub metadata_capacity: NonZeroUsize,
    /// Time to retain cached metadata. Type: `Duration`.
    pub metadata_ttl: Duration,
}

/// Retained application paths. Program-memory startup supplies the owner from
/// the process region, and path buffers move into it when parsing finishes.
pub struct FilesOwner {
    /// Selected shared ownership of the application’s configured file paths.
    paths: FileStorage,
}

/// Alternative ordinary or region-backed ownership of the application’s file paths.
enum FileStorage {
    /// Use the ordinary shared ownership or admission route.
    Ordinary(
        #[doc = "Configured file paths retained through application resource use."] Arc<Files>,
    ),
    /// Use ownership retained in a caller-provisioned region frame.
    Regional(
        #[doc = "Configured file paths retained through application resource use."]
        effect::memory::SharedFrameValue<Files>,
    ),
}

impl FilesOwner {
    ///
    /// # Errors
    ///
    /// Returns a memory error if one of the retained file-storage owners cannot be shared.
    pub fn try_clone(&self) -> Result<Self, effect::memory::MemoryError> {
        let paths = match &self.paths {
            FileStorage::Ordinary(paths) => FileStorage::Ordinary(Arc::clone(paths)),
            FileStorage::Regional(paths) => FileStorage::Regional(paths.try_clone()?),
        };
        Ok(Self { paths })
    }
}

impl std::ops::Deref for FilesOwner {
    /// Underlying resource exposed through this ownership wrapper.
    type Target = Files;

    /// Borrow the selected retained resource without changing its ownership state.
    fn deref(&self) -> &Files {
        match &self.paths {
            FileStorage::Ordinary(paths) => paths,
            FileStorage::Regional(paths) => paths.value(),
        }
    }
}
impl AppEnv {
    /// The explicit whole-program root retained by this service, when selected.
    /// Ordinary library construction has no program root; the CLI always selects it.
    #[must_use]
    pub fn program_memory(&self) -> Option<&effect::memory::Memory<'static>> {
        self.program.as_ref().map(AppProgramMemory::memory)
    }
    /// Whole-program backing report, when a root is selected.
    #[must_use]
    pub fn program_memory_report(&self) -> Option<effect::memory::MemoryReport> {
        self.program.as_ref().map(AppProgramMemory::report)
    }
    /// Bootstrap and process allocation counters for the selected adapter.
    #[must_use]
    pub fn program_allocator_usage(&self) -> Option<effect::memory::ProgramAllocatorUsage> {
        self.program.as_ref().map(AppProgramMemory::allocator_usage)
    }
}
/// Owns the configured application environment, runtime, and diagnostics.
pub struct LiveApp {
    /// Shared application capability environment. Type: `Arc<AppEnv>`.
    pub env: Arc<AppEnv>,
    /// Runtime that executes asynchronous application effects.
    pub runtime: effect_tokio::RuntimeOwner,
    /// Diagnostic events emitted during execution. Type: `Diagnostics`.
    pub diagnostics: Diagnostics,
}

/// Exclusive uninitialized shared allocation reserved before native provider construction begins.
struct SharedReservation<T>(
    #[doc = "Shared owner retaining the selected native resource or ordered failure records."]
    Arc<std::mem::MaybeUninit<T>>,
);

impl<T> SharedReservation<T> {
    /// Admit one operation’s backing before constructing or publishing its payload.
    fn reserve() -> Self {
        Self(Arc::<T>::new_uninit())
    }

    /// Initialize the reserved record and transfer it to its retained shared owner.
    fn publish(self, value: T) -> Arc<T> {
        let pointer = Arc::into_raw(self.0);
        // SAFETY: this private reservation has no Clone or Weak exposure.
        // into_raw transfers its only owner; no payload reference exists.
        // Initialize that exact allocation before restoring the counted owner.
        unsafe {
            pointer.cast_mut().write(std::mem::MaybeUninit::new(value));
            Arc::from_raw(pointer.cast::<T>())
        }
    }
}

/// Preallocated ordinary or regional storage used to publish a constructed native provider.
enum ProviderReservation<T: Send + Sync + 'static> {
    /// Use the ordinary shared ownership or admission route.
    Ordinary(
        #[doc = "Exclusive uninitialized shared allocation initialized exactly once during publication."]
         SharedReservation<T>,
    ),
    /// Use ownership retained in a caller-provisioned region frame.
    Regional(
        #[doc = "Exclusive unused frame retained until initialization or reservation rollback."]
        effect::memory::FrameReservation<'static, T>,
    ),
}

impl<T: Send + Sync + 'static> ProviderReservation<T> {
    /// Reserve ordinary shared ownership before constructing the provider payload.
    fn reserve_ordinary() -> Self {
        Self::Ordinary(SharedReservation::reserve())
    }

    /// Initialize the selected ownership backing and dispatch to its matching adapter constructor with the supplied input.
    fn publish_with<U, O>(
        self,
        value: T,
        input: U,
        ordinary: impl FnOnce(Arc<T>, U) -> O,
        regional: impl FnOnce(effect::memory::SharedFrameValue<T>, U) -> O,
    ) -> O {
        match self {
            Self::Ordinary(owner) => ordinary(owner.publish(value), input),
            Self::Regional(owner) => regional(owner.initialize_shared(value), input),
        }
    }

    /// Initialize the reserved record and transfer it to its retained shared owner.
    fn publish<O>(
        self,
        value: T,
        ordinary: impl FnOnce(Arc<T>) -> O,
        regional: impl FnOnce(effect::memory::SharedFrameValue<T>) -> O,
    ) -> O {
        match self {
            Self::Ordinary(owner) => ordinary(owner.publish(value)),
            Self::Regional(owner) => regional(owner.initialize_shared(value)),
        }
    }
}

impl LiveApp {
    /// Construct the owned application runtime and environment from explicit worker, admission and service policies; invalid runtime construction returns its defect.
    ///
    /// # Errors
    ///
    /// Returns a storage refusal or a Tokio, Rayon or provider initialization defect.
    pub fn new(config: AppConfig) -> Result<Self, effect::Defect> {
        Self::with_program_authority(config, None, None)
    }
    /// Start with the host's cancellation token. Tokio clock waits require a
    /// token with prepared observer storage.
    ///
    /// # Errors
    ///
    /// Returns a storage refusal or a Tokio, Rayon or provider initialization defect.
    pub fn new_with_cancellation(
        config: AppConfig,
        cancellation: Cancellation,
    ) -> Result<Self, effect::Defect> {
        Self::with_program_authority(config, None, Some(cancellation))
    }
    /// Activate the explicit process root before starting the existing providers.
    /// The same `AppEnv` owner retains it without a projection or wrapper control.
    ///
    /// # Errors
    ///
    /// Propagates program allocator activation failures and provider initialization defects.
    pub fn new_in_program_memory(
        config: AppConfig,
        mut program: AppProgramMemory,
    ) -> Result<Self, ManagedStartupError> {
        program
            .activate()
            .map_err(ManagedStartupError::ProgramMemory)?;
        Self::with_program_authority(config, Some(program), None)
            .map_err(ManagedStartupError::Provider)
    }
    /// Use the existing process root and the host's selected cancellation token.
    ///
    /// # Errors
    ///
    /// Propagates program allocator activation failures and provider initialization defects.
    pub fn new_in_program_memory_with_cancellation(
        config: AppConfig,
        mut program: AppProgramMemory,
        cancellation: Cancellation,
    ) -> Result<Self, ManagedStartupError> {
        program
            .activate()
            .map_err(ManagedStartupError::ProgramMemory)?;
        Self::with_program_authority(config, Some(program), Some(cancellation))
            .map_err(ManagedStartupError::Provider)
    }
    /// Construct providers and their environment while retaining the selected process root and cancellation authority.
    fn with_program_authority(
        config: AppConfig,
        mut program: Option<AppProgramMemory>,
        cancellation: Option<Cancellation>,
    ) -> Result<Self, effect::Defect> {
        let refused = |_| effect::Defect::from(effect::LibraryDefect::RuntimeStorageRefused);
        let env = SharedReservation::reserve();
        let cancellation = match cancellation {
            Some(cancellation) => cancellation,
            None => Cancellation::try_new().map_err(refused)?,
        };
        let task_limit = AdmissionCapacity::Bounded(config.task_admission);
        let cpu_limit = AdmissionCapacity::Bounded(config.cpu_admission);
        let blocking_limit = AdmissionCapacity::Bounded(config.blocking_admission);
        let (
            runtime_owner,
            cpu_owner,
            files_owner,
            [task_admission, cpu_admission, blocking_admission],
        ) = match program.as_mut() {
            Some(program) => {
                let providers = program
                    .providers
                    .get_mut()
                    .map_err(|_| effect::LibraryDefect::RuntimeStorageRefused)?
                    .take()
                    .ok_or(effect::LibraryDefect::RuntimeStorageRefused)?;
                let [tasks, cpu, blocking] = providers.admissions;
                (
                    ProviderReservation::Regional(providers.runtime),
                    ProviderReservation::Regional(providers.cpu_pool),
                    ProviderReservation::Regional(providers.files),
                    [
                        tasks.initialize(task_limit),
                        cpu.initialize(cpu_limit),
                        blocking.initialize(blocking_limit),
                    ],
                )
            }
            None => (
                ProviderReservation::reserve_ordinary(),
                ProviderReservation::reserve_ordinary(),
                ProviderReservation::reserve_ordinary(),
                [
                    effect::ProviderAdmission::try_new(task_limit).map_err(refused)?,
                    effect::ProviderAdmission::try_new(cpu_limit).map_err(refused)?,
                    effect::ProviderAdmission::try_new(blocking_limit).map_err(refused)?,
                ],
            ),
        };
        let runtime = app_runtime(&config)?;
        let runtime = runtime_owner.publish(
            runtime,
            effect_tokio::RuntimeOwner::Ordinary,
            effect_tokio::RuntimeOwner::Regional,
        );
        let provider_runtime = runtime
            .try_clone()
            .map_err(|_| effect::LibraryDefect::RuntimeStorageRefused)?;
        let pool = rayon::ThreadPoolBuilder::new()
            .num_threads(config.cpu_workers.get())
            .build()
            .map_err(|error| effect::Defect::from_io(std::io::Error::other(error)))?;
        let (diagnostics, logger, tracer) = app_telemetry(&config);
        let TokioProviders {
            tasks,
            blocking,
            clock,
        } = TokioProviders::with_admissions(
            provider_runtime,
            task_admission,
            blocking_admission,
            diagnostics.clone(),
        )?;
        let cpu = cpu_owner.publish_with(
            pool,
            cpu_admission,
            |pool, admission| RayonCpu::with_admission(pool, admission, diagnostics.clone()),
            |pool, admission| RayonCpu::with_prepared_pool(pool, admission, diagnostics.clone()),
        );
        let files = files_owner.publish(config.files, FileStorage::Ordinary, FileStorage::Regional);
        let env = env.publish(AppEnv {
            program,
            cancellation,
            tasks,
            cpu,
            blocking,
            clock,
            logger,
            tracer,
            files: FilesOwner { paths: files },
            retries: config.retries,
            retry_delay: config.retry_delay,
            metadata_capacity: config.metadata_capacity,
            metadata_ttl: config.metadata_ttl,
        });
        Ok(Self {
            env,
            runtime,
            diagnostics,
        })
    }
    /// Close admission and wait for accepted work using the selected shutdown observers.
    ///
    /// # Errors
    ///
    /// Returns an ownership or observer-storage refusal reported while stopping and draining the selected providers.
    pub async fn drain(&self) -> Result<(), effect::memory::MemoryError> {
        let tasks = self.env.tasks.stop();
        let cpu = self.env.cpu.stop();
        let blocking = self.env.blocking.stop();
        let tasks = match tasks {
            Ok(drain) => drain.wait().await,
            Err(error) => Err(error),
        };
        let cpu = match cpu {
            Ok(drain) => drain.wait().await,
            Err(error) => Err(error),
        };
        let blocking = match blocking {
            Ok(drain) => drain.wait().await,
            Err(error) => Err(error),
        };
        tasks.and(cpu).and(blocking)
    }
}
#[derive(Clone, Copy, PartialEq, Eq)]
/// Stable identity used by lib operations.
enum DocumentId {
    /// Identify the input resource or retain its input-domain failure.
    Input,
}
/// Build the configured multithreaded Tokio runtime, reporting construction failure as a defect.
fn app_runtime(config: &AppConfig) -> Result<tokio::runtime::Runtime, effect::Defect> {
    tokio::runtime::Builder::new_multi_thread()
        .worker_threads(config.async_workers.get())
        .max_blocking_threads(config.blocking_workers.get())
        .enable_all()
        .build()
        .map_err(effect::Defect::from_io)
}

/// Construct bounded diagnostics and redacting log and trace capabilities from application configuration.
fn app_telemetry(config: &AppConfig) -> (Diagnostics, Logger, Tracer) {
    let diagnostics = Diagnostics::new(
        DiagnosticCapacity::Bounded(config.telemetry_capacity),
        config.diagnostic_overflow,
    );
    let logger = Logger::new(
        config.log_level,
        diagnostics.clone(),
        |annotations| Ok(annotations.clone()),
        |event| StandardConsole.write(effect::ConsoleChannel::Error, &event.message),
    );
    let span_count = std::sync::atomic::AtomicUsize::new(usize::default());
    let tracer = Tracer::new(
        diagnostics.clone(),
        |annotations| Ok(annotations.clone()),
        move |_| {
            let ordinal = span_count
                .try_update(
                    std::sync::atomic::Ordering::Relaxed,
                    std::sync::atomic::Ordering::Relaxed,
                    |count| count.checked_add(NonZeroUsize::MIN.get()),
                )
                .map_err(|_| effect::Defect::from(effect::LibraryDefect::TraceCountOverflow))?;
            let ordinal = u64::try_from(ordinal)
                .map_err(|_| effect::Defect::from(effect::LibraryDefect::TraceCountOverflow))?;
            Ok(Some(SpanId::from_u64(ordinal)))
        },
        |_| Ok(()),
    );
    (diagnostics, logger, tracer)
}

/// The computed sample sum and size of the input document after a successful run.
pub struct Report {
    /// Sum of all validated input samples. Type: `i128`.
    pub sum: i128,
    /// The encoded bytes for input. Type: `u64`.
    pub input_bytes: u64,
}
/// Type alias for error in lib.
type Error = SharedValue<AppError>;

#[derive(Deserialize)]
#[serde(deny_unknown_fields, rename = "Input")]
/// Serde input representation that preserves allocation refusal separately from document decoding failures.
struct SystemInput {
    #[serde(deserialize_with = "decode_system_samples")]
    /// Decoded sample backing, sample-array layout, or reusable sample pool.
    samples: Result<Vec<i64>, effect::memory::MemoryError>,
}

/// Decode the samples sequence while preserving explicit vector reservation failures as memory errors.
fn decode_system_samples<'de, D: serde::Deserializer<'de>>(
    deserializer: D,
) -> Result<Result<Vec<i64>, effect::memory::MemoryError>, D::Error> {
    /// Serde sequence visitor that accumulates integer samples with checked storage reservation.
    struct Samples;

    impl<'de> serde::de::Visitor<'de> for Samples {
        /// Decoded samples or the explicit storage refusal encountered while collecting them.
        type Value = Result<Vec<i64>, effect::memory::MemoryError>;

        /// Describe the accepted input shape in Serde’s document-error diagnostics.
        fn expecting(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
            formatter.write_str("a sequence")
        }

        /// Read sample values sequentially, pre-reserving from any `size_hint` before checked insertion.
        fn visit_seq<S: serde::de::SeqAccess<'de>>(
            self,
            mut sequence: S,
        ) -> Result<Self::Value, S::Error> {
            let mut values = Vec::<i64>::new();
            if let Some(hint) = sequence.size_hint() {
                let _ = values.try_reserve(hint);
            }
            let mut samples = Ok(values);
            while let Some(sample) = sequence.next_element::<i64>()? {
                if let Ok(values) = &mut samples {
                    match values.try_reserve(1) {
                        Ok(()) => values.push(sample),
                        Err(_) => {
                            samples = Err(effect::memory::MemoryError::BackingAllocationFailed);
                        }
                    }
                }
            }
            Ok(samples)
        }
    }

    deserializer.deserialize_seq(Samples)
}

impl input_memory::SampleSink for Vec<i64> {
    /// Pre-reserve `Vec<i64>` capacity from the comma count inside the samples array.
    fn reserve_from_remaining(&mut self, remaining: &[u8]) {
        let estimated = remaining
            .iter()
            .copied()
            .take_while(|&byte| byte != b']')
            .filter(|&byte| byte == b',')
            .count()
            .saturating_add(1);
        let _ = self.try_reserve(estimated);
    }

    /// Append one decoded sample with checked reservation.
    fn push_sample(&mut self, sample: i64) -> bool {
        if self.try_reserve(1).is_err() {
            return false;
        }
        self.push(sample);
        true
    }
}

/// Decode one owned read, retaining distinct encoding, syntax and document errors.
fn parse_system_input(bytes: Vec<u8>) -> Result<LoadedSamples, AppError> {
    let mut direct = Vec::<i64>::new();
    if input_memory::try_parse_samples_direct(&bytes, &mut direct) {
        return Ok(LoadedSamples::System(direct));
    }
    drop(direct);
    let json = String::from_utf8(bytes)
        .map_err(|error| AppError::Resource(effect::Defect::from_utf8(error)))?;
    let input = match serde_json::from_str::<SystemInput>(&json) {
        Ok(input) => input,
        Err(error) if error.is_syntax() || error.is_eof() => {
            return Err(AppError::JsonSyntax(error));
        }
        Err(_) => {
            // Value validation gives syntax failures precedence and applies
            // last-value-wins semantics to duplicate object fields.
            let value: serde_json::Value =
                serde_json::from_str(&json).map_err(AppError::JsonSyntax)?;
            SystemInput::deserialize(&value).map_err(AppError::Document)?
        }
    };
    let samples = input.samples.map_err(AppError::Memory)?;
    if samples.is_empty() {
        return Err(AppError::EmptySamples);
    }
    Ok(LoadedSamples::System(samples))
}
///
/// # Returns
/// Type: `Effect<Vec<u8>, Error, AppEnv>`.
/// Returns a lazy `Effect` with the declared success, error, and environment types.
fn fetch(storage: &effect::EffectConstruction<AppEnv, Error>) -> Effect<Vec<u8>, Error, AppEnv> {
    let retained = match storage.try_clone() {
        Ok(retained) => retained,
        Err(error) => return Effect::construction_refused(storage, error),
    };
    effect_try_future! {
        with_env; storage: storage,
        body: move |env: Arc<AppEnv>, _| {
            let error_cell = SharedValue::<AppError>::reserve_with_construction(&retained);
            async move {
                let publish = error_cell.map_err(|error| SharedValue::new(AppError::Memory(error)))?;
                tokio::fs::read(&env.files.input).await
                    .map_err(|error| publish(AppError::Io(error)))
            }
        },
        on_error: std::convert::identity,
    }
}
///
/// # Returns
/// Type: `Effect<u64, AppError, AppEnv>`.
/// Returns a lazy `Effect` with the declared success, error, and environment types.
fn metadata<E: From<AppError> + Send + 'static>(
    storage: &effect::EffectConstruction<AppEnv, E>,
) -> Effect<u64, E, AppEnv> {
    effect_try_future! { with_env; storage: storage, body: |env: Arc<AppEnv>, _| async move {
        tokio::fs::metadata(&env.files.input)
            .await
            .map(|metadata| metadata.len())
    }, on_error: |error| E::from(AppError::Io(error)), }
}
/// Reads a JSON document, validates it and computes on Rayon.
///
/// Shares a concurrent metadata load, writes on the blocking provider and atomically
/// renames the supplied staging file. Both file paths and every scheduling limit are input.
///
/// # Returns
/// Type: `Effect<Report, Error, AppEnv>`.
/// Returns a lazy `Effect` with the declared success, error, and environment types.
pub fn application(
    storage: &effect::EffectConstruction<AppEnv, Error>,
    execution: &effect::PreparedScopedExecution<Error>,
) -> Effect<Report, Error, AppEnv> {
    application_stages(storage, execution, system_input(storage), |sum| {
        effect::effect_sync! { body: move || StagedOutput::System(sum), }
    })
}

/// Bounded chunk length for overflow-safe, SIMD-friendly `i64` summation.
///
/// With at most 4096 `i64` elements per chunk, the split 32-bit accumulators
/// stay strictly below `2^44` (`u64`) and `2^43` (`i64`) so neither can wrap.
const SAMPLE_SUM_CHUNK: usize = 4096;

/// Minimum sample count before fanning out across an active multi-threaded Rayon pool.
const PARALLEL_SUM_MIN_SAMPLES: usize = 65_536;

/// Internal marker for checked `i128` summation overflow.
#[derive(Clone, Copy)]
struct ArithmeticOverflow;

/// Sum a bounded chunk of at most `SAMPLE_SUM_CHUNK` `i64` samples without per-element branches.
///
/// Each `i64` equals `(sample >> 32) * 2^32 + (sample & 0xffff_ffff)`. Because
/// `chunk.len() <= SAMPLE_SUM_CHUNK`, neither `sum_lo` nor `sum_hi` can wrap,
/// allowing LLVM to vectorize over native 64-bit SIMD lanes.
#[inline]
fn sum_chunk(chunk: &[i64]) -> i128 {
    let low_mask = u64::from(u32::MAX);
    let mut sum_lo = 0u64;
    let mut sum_hi = 0i64;
    for &sample in chunk {
        sum_lo = sum_lo.wrapping_add(sample.cast_unsigned() & low_mask);
        sum_hi = sum_hi.wrapping_add(sample >> u32::BITS);
    }
    (i128::from(sum_hi) << u32::BITS).wrapping_add(i128::from(sum_lo))
}

/// Compute the checked `i128` sum of `samples` using overflow-safe bounded chunks.
///
/// Uses Rayon parallel chunk reduction only when already executing on a
/// multi-threaded Rayon pool and `samples.len() >= PARALLEL_SUM_MIN_SAMPLES`,
/// avoiding global pool initialization for non-Rayon or single-thread callers.
fn sum_samples(samples: &[i64]) -> Result<i128, ArithmeticOverflow> {
    if samples.len() >= PARALLEL_SUM_MIN_SAMPLES
        && rayon::current_thread_index().is_some()
        && rayon::current_num_threads() > 1
    {
        return samples
            .par_chunks(SAMPLE_SUM_CHUNK)
            .map(|chunk| Ok::<i128, ArithmeticOverflow>(sum_chunk(chunk)))
            .try_reduce(i128::default, |left, right| {
                left.checked_add(right).ok_or(ArithmeticOverflow)
            });
    }

    samples
        .chunks(SAMPLE_SUM_CHUNK)
        .try_fold(i128::default(), |total, chunk| {
            total
                .checked_add(sum_chunk(chunk))
                .ok_or(ArithmeticOverflow)
        })
}

/// Ordinary or managed decoded samples retained through the CPU calculation.
enum LoadedSamples {
    /// Use the ordinary system-backed representation retained here.
    System(#[doc = "Ordinary decoded integer samples retained through the CPU stage."] Vec<i64>),
    /// Use the managed data or scope backing retained by this variant.
    Managed(
        #[doc = "Managed decoded samples together with their input-run admission lease."]
        input_memory::Samples,
    ),
}

impl LoadedSamples {
    /// Create the CPU stage that checks cancellation and computes the sample sum with overflow detection.
    fn sum<R, E>(
        self,
        storage: &effect::EffectConstruction<R, SharedValue<E>>,
    ) -> Effect<i128, SharedValue<E>, R>
    where
        R: HasCpuExecutor + Send + Sync + 'static,
        E: From<AppError> + Send + 'static,
    {
        let publish_error = match SharedValue::<E>::reserve_with_construction(storage) {
            Ok(publish) => publish,
            Err(error) => return Effect::construction_refused(storage, error),
        };
        effect_try_cpu! {
            once;
            storage: storage,
            body |_cancel| {
                let samples = match &self {
                    Self::System(samples) => samples.as_slice(),
                    Self::Managed(samples) => samples.as_slice(),
                };
                sum_samples(samples)
            },
            on_error: move |_| publish_error(E::from(AppError::ArithmeticOverflow)),
        }
    }
}

/// Ordinary or memory-backed output payload retained until its staging-file write finishes.
enum StagedOutput {
    /// Use the ordinary system-backed representation retained here.
    System(
        #[doc = "Numeric observation or computed output preserved in its native representation."]
        i128,
    ),
    /// Use the managed data or scope backing retained by this variant.
    Managed(
        #[doc = "Bounded formatted output retained until its staging-file write completes."]
        OutputBytes,
    ),
}

impl StagedOutput {
    /// Write the retained payload to the selected output without discarding I/O or capacity failures.
    fn write(&self, mut file: &File) -> std::io::Result<()> {
        match self {
            Self::System(sum) => writeln!(file, "{sum}"),
            Self::Managed(bytes) => file.write_all(bytes.as_bytes()),
        }?;
        file.sync_all()
    }
}

/// Load and decode ordinary input through the blocking executor while preserving application error causes.
fn system_input(
    storage: &effect::EffectConstruction<AppEnv, Error>,
) -> Effect<LoadedSamples, Error, AppEnv> {
    let retain = effect! { retain_construction; storage: storage, };
    effect! {
        storage: storage;
        let selected = retain.clone()?;
        let (retries, delay) = service! { storage: &selected, env |env: &AppEnv| { (env.retries, env.retry_delay) }, }?;
        let schedule: effect::Schedule<Error, ()> = effect::schedule! {
            storage: &selected,
            state: 0usize,
            step: move |attempt, _, _, _| {
                Ok(((), (*attempt < retries).then(|| (delay, attempt + 1))))
            },
        };
        let publish_error = admit_error(&selected)?;
        let bytes = effect_retry! { program: fetch(&selected), storage: &selected, schedule: schedule, }?;
        effect_try_sync! {
            once;
            storage: &selected,
            body: move || parse_system_input(bytes),
            on_error: publish_error,
        }?
    }
}

/// Retain an application failure in the shared domain-error representation used by the pipeline.
fn shared_error<E: From<AppError> + Send + 'static>(error: AppError) -> SharedValue<E> {
    SharedValue::new(E::from(error))
}

/// Create a failing stage after admitting the domain error into the selected shared storage.
fn admit_error<R, E>(
    storage: &effect::EffectConstruction<R, SharedValue<E>>,
) -> Effect<impl FnOnce(AppError) -> SharedValue<E> + Send + 'static + use<R, E>, SharedValue<E>, R>
where
    R: Send + Sync + 'static,
    E: From<AppError> + Send + 'static,
{
    match SharedValue::<E>::reserve_with_construction(storage) {
        Ok(publish) => effect::effect_sync! {
            once; storage: storage, body: move || move |error| publish(E::from(error)),
        },
        Err(error) => Effect::construction_refused(storage, error),
    }
}

/// Acquire the staging file and register rollback cleanup before output is written.
fn staging_binding<E: From<AppError> + Send + 'static>(
    storage: &effect::EffectConstruction<AppEnv, SharedValue<E>>,
    files: Result<FilesOwner, effect::memory::MemoryError>,
    publish_create_error: impl FnOnce(AppError) -> SharedValue<E> + Send + 'static,
    publish_release_error: impl FnOnce(AppError) -> SharedValue<E> + Send + 'static,
) -> effect::ResourceBinding<File, SharedValue<E>, AppEnv> {
    let acquire = effect_try_blocking! {
        once;
        storage: storage,
        body |_cancel| {
            let files = files.map_err(AppError::Memory)?;
            File::options()
                .write(true)
                .create_new(true)
                .open(&files.staging)
                .map_err(AppError::Io)
        },
        on_error: publish_create_error,
    };
    let release_error = effect::memory::MetadataLock::new(Some(publish_release_error));
    let binding = effect::effect_resource! {
        binding_future;
        storage: storage, acquire: acquire,
        release |file: File, _outcome, environment: Arc<AppEnv>, _native| {
            let publish_error = release_error.with(Option::take);
            async move {
                drop(file);
                match tokio::fs::remove_file(&environment.files.staging).await {
                    Ok(()) => Exit::Success(()),
                    Err(error) if error.kind() == std::io::ErrorKind::NotFound => Exit::Success(()),
                    Err(error) => publish_error.map_or_else(
                        || Exit::Die(effect::LibraryDefect::ResourceReleasedTwice.into()),
                        |publish| Exit::Fail(publish(AppError::Io(error))),
                    ),
                }
            }
        },
    };
    binding
}

/// Application Effect with shared error ownership and the concrete application environment.
type AppEffect<A, E> = Effect<A, SharedValue<E>, AppEnv>;

/// Retained staging file handle, formatted output payload, and file paths for commit.
struct PreparedStage {
    /// Open staging file handle managed by the resource scope.
    file: effect::ResourceValue<File>,
    /// Formatted output payload to write to the staging file.
    output: StagedOutput,
    /// Shared configured staging and output paths for final commit.
    files: Result<FilesOwner, effect::memory::MemoryError>,
}

/// Write the prepared output to staging, close its resource, and commit it to the configured output path.
fn write_staged_output<E: From<AppError> + Send + 'static>(
    selected: AppEffect<effect::EffectConstruction<AppEnv, SharedValue<E>>, E>,
    stage: AppEffect<PreparedStage, E>,
    sum: i128,
    input_bytes: u64,
) -> AppEffect<Report, E> {
    effect! {
        let selected = selected.clone();
        let stage = stage.clone();
        let PreparedStage {
            file: stage,
            output,
            files,
        } = stage?;
        let selected = selected?;
        let publish_write_error = admit_error(&selected)?;
        let publish_commit_error = admit_error(&selected)?;
        effect_try_blocking! {
            once;
            storage: &selected,
            body |_cancel| { stage.with(|file| output.write(file)).map_err(AppError::Resource)?.map_err(AppError::Io) },
            on_error: publish_write_error,
        }?;
        effect_try_future! {
            once;
            storage: &selected,
            body |_cancel| {
                async move {
                    let files = files.map_err(AppError::Memory)?;
                    tokio::fs::rename(&files.staging, &files.output)
                        .await
                        .map_err(AppError::Io)
                }
            },
            on_error: publish_commit_error,
        }?;
        Report { sum, input_bytes }
    }
}

/// Construction storage retained by the application’s input, compute, and output stage recipes.
struct ApplicationStageRecipes<E: Send + 'static> {
    /// Prepared metadata bytes or recipes retained for this operation.
    metadata: Effect<u64, E, AppEnv>,
    /// Prepared storage funding shared ownership used by application stages.
    retain: AppEffect<effect::EffectConstruction<AppEnv, SharedValue<E>>, E>,
    /// Construction storage funding the application stage body.
    body_storage: effect::EffectConstruction<AppEnv, SharedValue<E>>,
    /// Prepared runtime frames funding scoped resource use and cleanup.
    resource_execution: effect::PreparedScopedExecution<SharedValue<E>>,
}

/// Prepare construction pools for each application stage under the selected program-memory authority.
fn application_stage_recipes<E: From<AppError> + Send + 'static>(
    storage: &effect::EffectConstruction<AppEnv, SharedValue<E>>,
    execution: &effect::PreparedScopedExecution<SharedValue<E>>,
) -> Result<ApplicationStageRecipes<E>, effect::memory::MemoryError> {
    let metadata_storage = storage.with_capacity(|error| E::from(AppError::Memory(error)))?;
    let metadata = metadata(&metadata_storage);
    if let Some(error) = metadata.construction_error() {
        return Err(error);
    }
    let retain = effect! { retain_construction; storage: storage, };
    let body_storage = storage.try_clone()?;
    let resource_execution = execution.try_clone()?;
    Ok(ApplicationStageRecipes {
        metadata,
        retain,
        body_storage,
        resource_execution,
    })
}

/// Compose the input load, checked CPU computation, and staged output commit into one application run.
fn application_stages<E: From<AppError> + Send + 'static>(
    storage: &effect::EffectConstruction<AppEnv, SharedValue<E>>,
    execution: &effect::PreparedScopedExecution<SharedValue<E>>,
    input: Effect<LoadedSamples, SharedValue<E>, AppEnv>,
    prepare_output: impl Fn(i128) -> Effect<StagedOutput, SharedValue<E>, AppEnv>
    + Clone
    + Send
    + Sync
    + 'static,
) -> Effect<Report, SharedValue<E>, AppEnv> {
    let ApplicationStageRecipes {
        metadata,
        retain,
        body_storage,
        resource_execution,
    } = match application_stage_recipes(storage, execution) {
        Ok(recipes) => recipes,
        Err(error) => return Effect::construction_refused(storage, error),
    };
    span! {
        name: stringify!(application),
        storage: storage,
        effect: effect_scope! {
        storage: storage, execution: execution,
        body: move |scope: Scope<SharedValue<E>>| {
            let body_storage = match body_storage.try_clone() {
                Ok(storage) => storage,
                Err(error) => return Effect::construction_refused(&body_storage, error),
            };
            let input = input.clone();
            let metadata = metadata.clone();
            let prepare_output = prepare_output.clone();
            let retain = retain.clone();
            let resource_execution = effect::effect_from_result! {
                once; storage: &body_storage,
                result: resource_execution.try_clone().map_err(|error| body_storage.capacity_error(error)),
            };
            let sequence_storage = match body_storage.try_clone() {
                Ok(storage) => storage,
                Err(error) => return Effect::construction_refused(&body_storage, error),
            };
            effect! {
            storage: &sequence_storage;
            let resource_execution = resource_execution.clone();
            let scope = scope.try_clone();
            let input = input.clone();
            let metadata = metadata.clone();
            let prepare_output = prepare_output.clone();
            let retain = retain.clone();
            let scope = effect::effect_from_result! { once; storage: &body_storage,
                result: scope.map_err(|error| body_storage.capacity_error(error)),
            }?;
            let selected = retain?;
            let (create_files, rename_files, capacity, ttl) = service! {
                storage: &selected,
                env |environment: &AppEnv| { (environment.files.try_clone(), environment.files.try_clone(), environment.metadata_capacity, environment.metadata_ttl) },
            }?;
            let samples = input?;
            let cache_scope = effect::effect_from_result! { once; storage: &selected,
                result: scope.try_clone().map_err(|error| selected.capacity_error(error)),
            }?;
            let cache = cache! {
                storage: &selected,
                scope: cache_scope,
                config: CachePolicy::functions(CacheCapacity::Bounded(capacity), DocumentId::eq, |_: &E| false),
                options: CacheOptions { ttl: CacheTtl::Fixed(Some(ttl)), admission: CacheAdmission::Unbounded },
                load: move |_| metadata.clone(),
            }?;
            let compute = effect_scope! { fork; scope: scope, program: samples.sum::<_, E>(&selected), }?;
            let inspect = effect_scope! { fork; scope: scope, program: cache! { cache: cache, get: DocumentId::Input, }, }?;
            let sum = effect_scope! { join; fiber: compute, }?;
            let input_bytes = effect_scope! { join; fiber: inspect, }?;
            let input_bytes = effect_try_sync! {
                body { input_bytes.with(|bytes| *bytes) },
                on_error |defect| { shared_error::<E>(AppError::Resource(defect)) },
            }?;
            let output = prepare_output(sum)?;
            let publish_create_error = admit_error(&selected)?;
            let publish_release_error = admit_error(&selected)?;
            let binding = staging_binding(&selected, create_files, publish_create_error, publish_release_error);
            let resource_execution = resource_execution?;
            let body_storage = effect! { retain_construction; storage: &selected, };
            let output = effect::memory::MetadataLock::new(Some((output, rename_files)));
            effect::effect_resource! {
                use;
                binding: binding, storage: &selected, execution: &resource_execution,
                body: move |stage: effect::ResourceValue<File>| {
                    let selected = body_storage.clone();
                    let stage = effect::effect_from_option! {
                        once;
                        value: output.with(Option::take).map(|(output, files)| PreparedStage { file: stage, output, files }),
                        missing: || shared_error::<E>(AppError::Resource(effect::LibraryDefect::ResourceReleasedTwice.into())),
                    };
                    write_staged_output(selected, stage, sum, input_bytes)
                },
            }?
            }
        },
        },
    }
}
#[must_use]
/// Render every terminal channel as a human-readable command-line result.
/// This consumes the complete exit, including retained cleanup failures.
///
/// # Parameters
/// - `outcome` (`Exit<Report, Error>`): Complete terminal outcome, including expected errors and cleanup failures.
///
/// # Returns
/// Type: `String`.
pub fn describe(outcome: Exit<Report, Error>) -> String {
    try_describe(outcome).unwrap_or_else(|error| error.to_string())
}

/// Format a complete terminal message with checked growth on the system route.
///
/// # Errors
///
/// Returns a checked output-growth or formatting error.
pub fn try_describe(outcome: Exit<Report, Error>) -> Result<String, OutputMemoryError> {
    let mut output = TerminalText::default();
    match outcome {
        Exit::Success(report) => output.append(format_args!(
            "sum={} input_bytes={}",
            report.sum, report.input_bytes,
        ))?,
        Exit::Fail(error) => append_error(&mut output, &error)?,
        Exit::Die(defect) => output.append(format_args!("{defect:?}"))?,
        Exit::Interrupted => output.append(format_args!("Interrupted"))?,
        Exit::FinalizationFailed(details) => {
            output.append(format_args!("cleanup failed after "))?;
            match details.primary {
                effect::PrimaryOutcome::Succeeded => output.append(format_args!("Succeeded"))?,
                effect::PrimaryOutcome::Failed(error) => append_error(&mut output, &error)?,
                effect::PrimaryOutcome::Defected(defect) => {
                    output.append(format_args!("{defect:?}"))?;
                }
                effect::PrimaryOutcome::WasInterrupted => {
                    output.append(format_args!("Interrupted"))?;
                }
            }
            output.append(format_args!(": ["))?;
            let mut failure = TerminalText::default();
            for (index, entry) in std::iter::once(details.first)
                .chain(details.rest)
                .enumerate()
            {
                if index != 0 {
                    output.append(format_args!(", "))?;
                }
                failure.bytes.clear();
                append_cleanup(&mut failure, entry)?;
                output.append(format_args!("{:?}", failure.bytes.as_str()))?;
            }
            output.append(format_args!("]"))?;
        }
    }
    Ok(output.bytes)
}

#[derive(Default)]
/// Terminal-message builder that tracks fallible string allocation while implementing formatting.
struct TerminalText {
    /// Backing bytes retained for this record, layout, or bounded output.
    bytes: String,
    /// Whether terminal text growth has encountered an allocation refusal.
    allocation_failed: bool,
}

impl fmt::Write for TerminalText {
    /// Append formatted text through the selected output backing and report formatter failure on refusal.
    fn write_str(&mut self, text: &str) -> fmt::Result {
        if self.bytes.try_reserve(text.len()).is_err() {
            self.allocation_failed = true;
            return Err(fmt::Error);
        }
        self.bytes.push_str(text);
        Ok(())
    }
}

impl TerminalText {
    /// Append formatted content while preserving the first backing-storage refusal.
    fn append(&mut self, arguments: fmt::Arguments<'_>) -> Result<(), OutputMemoryError> {
        let formatted = fmt::write(self, arguments);
        if self.allocation_failed {
            return Err(effect::memory::MemoryError::BackingAllocationFailed.into());
        }
        formatted.map_err(OutputMemoryError::Formatter)
    }
}

/// Render an application failure into the selected terminal-output backing.
fn append_error(output: &mut TerminalText, error: &Error) -> Result<(), OutputMemoryError> {
    let start = output.bytes.len();
    match error.with(|error| output.append(format_args!("{error:?}"))) {
        Ok(formatted) => formatted,
        Err(defect) => {
            output.bytes.truncate(start);
            output.append(format_args!("{defect:?}"))
        }
    }
}

/// Render the original exit and all cleanup failures without dropping terminal-outcome details.
fn append_cleanup(
    output: &mut TerminalText,
    failure: effect::CleanupFailure<Error>,
) -> Result<(), OutputMemoryError> {
    match failure {
        effect::CleanupFailure::ReleaseFailure(error) => append_error(output, &error),
        effect::CleanupFailure::ReleaseDefect(defect) => output.append(format_args!("{defect:?}")),
        effect::CleanupFailure::ReleaseInterrupted => output.append(format_args!("Interrupted")),
    }
}

/// Run the CPU summation stage for one document, adding into `total` and reusing one shared overflow error.
fn sum_document_into(
    storage: &effect::EffectConstruction<AppEnv, Error>,
    total: i128,
    samples: Vec<i64>,
    overflow: &Error,
) -> Effect<i128, Error, AppEnv> {
    let overflow = match overflow.try_clone() {
        Ok(overflow) => overflow,
        Err(error) => return Effect::construction_refused(storage, error),
    };
    effect_try_cpu! {
        once;
        storage: storage,
        body |_cancel| {
            let partial = sum_samples(samples.as_slice())?;
            total.checked_add(partial).ok_or(ArithmeticOverflow)
        },
        on_error: move |_| overflow,
    }
}

/// Sequential application state across async CPU boundaries uses ordinary Rust
/// mutation. Each document and each partial sum moves into its next step.
///
/// # Parameters
/// - `factory` (`impl Fn() -> Vec<Input> + Send + Sync + 'static`): Factory invoked to create fresh data for an execution.
///
/// # Returns
/// Type: `Effect<i128, Error, AppEnv>`.
/// Returns a lazy `Effect` with the declared success, error, and environment types.
pub fn sum_documents(
    storage: &effect::EffectConstruction<AppEnv, Error>,
    scopes: &effect::PreparedScopePool<Error>,
    factory: impl Fn() -> Vec<Input> + Send + Sync + 'static,
) -> Effect<i128, Error, AppEnv> {
    let factory = match storage.capture(factory) {
        Ok(factory) => factory,
        Err(error) => return Effect::construction_refused(storage, error),
    };
    let retain = effect! { retain_construction; storage: storage, };
    effect! {
        storage: storage; scopes: scopes;
        let retain = retain.clone();
        let factory = factory.try_clone();
        let selected = retain?;
        let documents = match factory {
            Ok(factory) => effect::effect_sync! {
                storage: &selected, body: move || (factory.value())(),
            },
            Err(error) => Effect::construction_refused(&selected, error),
        }?;
        let mut total = i128::default();
        if !documents.is_empty() {
            let overflow = effect::effect_from_result! {
                once;
                storage: &selected,
                result: SharedValue::<AppError>::reserve_with_construction(&selected)
                    .map(|publish| publish(AppError::ArithmeticOverflow))
                    .map_err(|error| selected.capacity_error(error)),
            }?;
            for input in documents {
                total = sum_document_into(&selected, total, input.samples, &overflow)?;
            }
        }
        total
    }
}
