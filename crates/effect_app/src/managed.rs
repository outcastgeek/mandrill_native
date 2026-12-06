//! Application data storage backed by one caller-budgeted memory plan.

use crate::input_memory::{InputLoadError, InputMemory};
use crate::output_memory::{OutputBytes, OutputMemory, OutputMemoryError};
use crate::{
    AppConfig, AppEnv, AppError, LiveApp, LoadedSamples, Report, SharedReservation, StagedOutput,
    application_stages,
};
use effect::memory::{
    Bytes, HasMemory, Memory, MemoryError, MemoryPolicy, MemoryReport, Partition, ProgramAllocator,
    ProgramAllocatorError, ProgramAllocatorUsage, RegionId,
};
use effect::{
    Cancellation, Defect, Effect, EffectEnvironment, Exit, SharedValue, effect, effect_future,
    effect_retry, effect_try_blocking, effect_try_sync, memory, schedule,
};
use std::alloc::{Allocator, Layout, System};
use std::fmt;
use std::num::NonZeroUsize;
use std::sync::{Arc, Mutex};

/// Fixed managed backing and per-run bounds, expressed in bytes and items.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct AppMemoryLimits {
    /// Total region budget, including its allocator metadata and padding.
    pub total_bytes: Bytes,
    /// Largest accepted input file in bytes.
    pub input_bytes: NonZeroUsize,
    /// Bytes available in one staged or console message.
    pub output_bytes: NonZeroUsize,
    /// Maximum count of decoded samples in one run.
    pub samples: NonZeroUsize,
    /// Number of data workspaces provisioned for simultaneously owned operations.
    pub runs: NonZeroUsize,
}

/// Select working-set allocation policy. [`LiveApp::new`] remains the system mode.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum AppMemoryMode {
    /// Allocate and recycle data in the fixed backing while running.
    BoundedAllocation,
    /// Prepare data backing before startup and lease it when running.
    PreparedReuse,
}

impl AppMemoryMode {
    /// Map the selected application data mode to its corresponding memory allocation policy.
    const fn policy(self) -> MemoryPolicy {
        match self {
            Self::BoundedAllocation => MemoryPolicy::BoundedAllocation,
            Self::PreparedReuse => MemoryPolicy::PreparedReuse,
        }
    }
}

/// One caller-configured process root, selected by the final binary.
///
/// Construct its bounded root with `MemoryPlan::prepare_borrowed` or `prepare_in`.
/// The data partition funds a child backing with the user's selected data policy;
/// the process partition funds residual global calls. Their physical bytes belong
/// to the same root allocation and remain owned through all deferred frees.
///
/// The whole-program budget must include this root's full backing, the complete
/// static bootstrap object, and the static `ProgramAllocator` object. Data partition
/// capacity must also cover the root allocation header/padding around the child
/// backing described by `AppMemoryLimits::total_bytes`. No global is selected by
/// this library; the final binary must select the supplied allocator itself.
pub struct AppProgramMemory {
    /// Whole-program memory root retained through service shutdown.
    root: Memory<'static>,
    /// Region identifier selected for managed application data.
    data_region: RegionId,
    /// Region identifier selected for program process allocations.
    process_region: RegionId,
    /// Selected allocator handle retained with its program-memory authority.
    allocator: &'static ProgramAllocator,
    /// Whether this program owner has activated its process allocator.
    activated: bool,
    /// Native provider capabilities retained together for ordered shutdown.
    pub(crate) providers: Mutex<Option<ProgramProviderMemory>>,
}

/// Program-root reservations used to construct native providers without losing process allocation authority.
pub struct ProgramProviderMemory {
    /// Prepared provider admission owners reserved from the program root.
    pub(crate) admissions: [effect::ProviderAdmissionReservation; 3],
    /// Shared managed input and output workspace retained by the environment.
    workspace: Option<effect::memory::FrameReservation<'static, Workspace>>,
    /// Shared configured input, staging, and final output paths.
    pub(crate) files: effect::memory::FrameReservation<'static, crate::Files>,
    /// Reserved ownership frame for the application’s native Rayon pool.
    pub(crate) cpu_pool: effect::memory::FrameReservation<'static, rayon::ThreadPool>,
    /// Selected native runtime owner; its lifetime covers admitted work and timer retirement.
    pub(crate) runtime: effect::memory::FrameReservation<'static, tokio::runtime::Runtime>,
}

/// Invalid root selection or refusal to install its process allocation authority.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum AppProgramMemoryError {
    /// Data backing and process traffic must have distinct partitions.
    AliasedRegions,
    /// Physical memory preparation or storage admission failed.
    Memory(#[doc = "Original typed cause retained for this failure."] MemoryError),
    /// Program allocator installation or activation failed.
    Allocator(#[doc = "Original typed cause retained for this failure."] ProgramAllocatorError),
}
impl fmt::Display for AppProgramMemoryError {
    /// Format this adapter value while preserving its retained diagnostic and ownership state.
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::AliasedRegions => formatter.write_str("data and process regions must differ"),
            Self::Memory(error) => fmt::Display::fmt(error, formatter),
            Self::Allocator(error) => fmt::Display::fmt(error, formatter),
        }
    }
}
impl std::error::Error for AppProgramMemoryError {}
impl AppProgramMemory {
    /// Reserve the application provider owners before sealing the bounded root.
    /// Provider limits are filled in after configuration parsing.
    ///
    /// # Errors
    ///
    /// Rejects aliased regions or prepared-only backing and propagates selected-region validation and provider-storage reservation errors.
    pub fn from_prepared(
        root: effect::memory::PreparedMemory<'static>,
        data_region: RegionId,
        process_region: RegionId,
        allocator: &'static ProgramAllocator,
    ) -> Result<Self, AppProgramMemoryError> {
        if data_region == process_region {
            return Err(AppProgramMemoryError::AliasedRegions);
        }
        if root.policy() == MemoryPolicy::PreparedReuse {
            return Err(AppProgramMemoryError::Memory(MemoryError::PreparedOnly));
        }
        root.allocator(data_region)
            .map_err(AppProgramMemoryError::Memory)?;
        root.allocator(process_region)
            .map_err(AppProgramMemoryError::Memory)?;
        let reserve = || {
            effect::ProviderAdmission::reserve(&root, process_region, 1)
                .map_err(AppProgramMemoryError::Memory)
        };
        let admissions = [reserve()?, reserve()?, reserve()?];
        let workspace = root
            .frames(process_region, 1, Layout::new::<Workspace>())
            .and_then(|frames| frames.reserve())
            .map_err(AppProgramMemoryError::Memory)?;
        let files = root
            .frames(process_region, 1, Layout::new::<crate::Files>())
            .and_then(|frames| frames.reserve())
            .map_err(AppProgramMemoryError::Memory)?;
        let cpu_pool = root
            .frames(process_region, 1, Layout::new::<rayon::ThreadPool>())
            .and_then(|frames| frames.reserve())
            .map_err(AppProgramMemoryError::Memory)?;
        let runtime = root
            .frames(process_region, 1, Layout::new::<tokio::runtime::Runtime>())
            .and_then(|frames| frames.reserve())
            .map_err(AppProgramMemoryError::Memory)?;
        Ok(Self {
            root: root.seal(),
            data_region,
            process_region,
            allocator,
            activated: false,
            providers: Mutex::new(Some(ProgramProviderMemory {
                admissions,
                workspace: Some(workspace),
                files,
                cpu_pool,
                runtime,
            })),
        })
    }
    /// Install this exact root before command parsing or provider startup.
    /// Reusing this already-activated capability does not reinstall the adapter;
    /// a distinct capability still receives `AlreadyActivated` from the adapter.
    ///
    /// # Errors
    ///
    /// Returns the selected process allocator activation error; an already activated capability is left installed.
    pub fn activate(&mut self) -> Result<(), AppProgramMemoryError> {
        if !self.activated {
            self.allocator
                .activate(&self.root, self.process_region)
                .map_err(AppProgramMemoryError::Allocator)?;
            self.activated = true;
        }
        Ok(())
    }
    /// Shared root backing retained by the selected application environment.
    #[must_use]
    pub const fn memory(&self) -> &Memory<'static> {
        &self.root
    }
    /// Complete shared root budget, including its control, padding and payloads.
    #[must_use]
    pub const fn report(&self) -> MemoryReport {
        self.root.report()
    }
    #[must_use]
    /// Read bootstrap and process allocation counters from the selected program allocator.
    pub fn allocator_usage(&self) -> ProgramAllocatorUsage {
        self.allocator.usage()
    }
}

/// Failure to provision the selected memory configuration or existing providers.
#[derive(Debug)]
pub enum ManagedStartupError {
    /// Region layout or backing was refused before opening providers.
    Memory(#[doc = "Original typed cause retained for this failure."] MemoryError),
    /// An existing provider could not start.
    Provider(#[doc = "Original typed cause retained for this failure."] Defect),
    /// The caller-selected process root could not be installed.
    ProgramMemory(#[doc = "Original typed cause retained for this failure."] AppProgramMemoryError),
}

impl fmt::Display for ManagedStartupError {
    /// Format this adapter value while preserving its retained diagnostic and ownership state.
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Memory(error) => fmt::Display::fmt(error, formatter),
            Self::Provider(error) => write!(formatter, "provider startup failed: {error:?}"),
            Self::ProgramMemory(error) => fmt::Display::fmt(error, formatter),
        }
    }
}
impl std::error::Error for ManagedStartupError {}

impl From<MemoryError> for ManagedStartupError {
    /// Preserve the source error in the corresponding typed adapter failure.
    fn from(error: MemoryError) -> Self {
        Self::Memory(error)
    }
}

/// Typed application errors when the data workspaces are selected.
pub enum ManagedAppError {
    /// Existing application work or file failure.
    Application(#[doc = "Original typed cause retained for this failure."] AppError),
    /// Input workspace, read or decoded document failure.
    Input(#[doc = "Original typed cause retained for this failure."] InputLoadError),
    /// The staged output could not be formatted into managed backing.
    Output(#[doc = "Original typed cause retained for this failure."] OutputMemoryError),
}

impl fmt::Debug for ManagedAppError {
    /// Format this adapter value while preserving its retained diagnostic and ownership state.
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Application(error) => fmt::Debug::fmt(error, formatter),
            Self::Input(error) => formatter.debug_tuple("Input").field(error).finish(),
            Self::Output(error) => formatter.debug_tuple("Output").field(error).finish(),
        }
    }
}

impl From<AppError> for ManagedAppError {
    /// Preserve the source error in the corresponding typed adapter failure.
    fn from(error: AppError) -> Self {
        Self::Application(error)
    }
}

/// Shared managed-application failure retained by Effect stages and terminal formatting.
type ManagedError = SharedValue<ManagedAppError>;
/// Region identifier used for managed application data fixtures.
const DATA: RegionId = RegionId::named("application-data");

/// Managed input and output storage together with its owning memory region.
struct Workspace {
    /// Configured input path or retained input-memory workspace.
    input: InputMemory,
    /// Prepared storage retaining input-domain failures without escaping the selected memory policy.
    input_errors: effect::PreparedSharedValuePool<ManagedAppError>,
    /// Configured final output path or retained output-memory workspace.
    output: OutputMemory,
    /// Owning memory authority retained while workspace backing remains live.
    memory: Memory<'static>,
}

/// Ordinary or process-region ownership of the managed application workspace.
enum WorkspaceOwner {
    /// Use the ordinary system-backed representation retained here.
    System(#[doc = "Managed input and output workspace retained through application execution."] Arc<Workspace>),
    /// Use ownership retained in a caller-provisioned region frame.
    Regional(#[doc = "Managed input and output workspace retained through application execution."] effect::memory::SharedFrameValue<Workspace>),
}

impl std::ops::Deref for WorkspaceOwner {
    /// Underlying resource exposed through this ownership wrapper.
    type Target = Workspace;

    /// Borrow the selected retained resource without changing its ownership state.
    fn deref(&self) -> &Workspace {
        match self {
            Self::System(workspace) => workspace,
            Self::Regional(workspace) => workspace.value(),
        }
    }
}

impl Workspace {
    /// Provision the selected typed backing and control storage before publishing the adapter.
    fn prepare(limits: AppMemoryLimits, mode: AppMemoryMode) -> Result<Self, MemoryError> {
        Self::prepare_in(limits, mode, System)
    }
    /// Provision the managed storage from the selected allocator, preserving layout and capacity failures.
    fn prepare_in<A: Allocator + Send + Sync + 'static>(
        limits: AppMemoryLimits,
        mode: AppMemoryMode,
        allocator: A,
    ) -> Result<Self, MemoryError> {
        let policy = mode.policy();
        // On retry the previous failure can still be live while the next
        // attempt reserves its publication cell.
        let input_error_slots = limits
            .runs
            .get()
            .checked_mul(2)
            .ok_or(MemoryError::ArithmeticOverflow)?;
        let required = InputMemory::storage_bytes(limits, policy)?
            .checked_add(OutputMemory::storage_bytes(policy, limits)?)?
            .checked_add(
                effect::PreparedSharedValuePool::<ManagedAppError>::storage_bytes(
                    input_error_slots,
                )?,
            )?;
        if required > limits.total_bytes {
            return Err(MemoryError::BudgetExceeded {
                required,
                available: limits.total_bytes,
            });
        }
        let partitions = [Partition {
            id: DATA,
            capacity: limits.total_bytes,
        }];
        let memory = memory! {
            plan; total: limits.total_bytes, partitions: &partitions, metadata: DATA, policy: policy,
        }?.prepare_in(allocator)?;
        let input = InputMemory::prepare(&memory, DATA, limits)?;
        let input_errors =
            effect::PreparedSharedValuePool::prepare(&memory, DATA, input_error_slots)?;
        let output = OutputMemory::prepare(&memory, DATA, limits)?;
        Ok(Self {
            input,
            input_errors,
            output,
            memory: memory.seal(),
        })
    }
}

/// Selected data capabilities alongside the existing provider environment.
#[derive(EffectEnvironment)]
#[effect_environment(
    memory(get = &self.workspace.memory, lifetime = 'static),
    cancellation = &self.app.cancellation,
)]
/// Application environment retaining the managed workspace alongside its native providers.
pub struct ManagedAppEnv {
    /// Native application environment retained alongside managed data storage.
    app: Arc<AppEnv>,
    /// Shared managed input and output workspace retained by the environment.
    workspace: WorkspaceOwner,
}

/// Existing live providers and the explicitly selected managed data environment.
pub struct ManagedLiveApp {
    /// The same providers and runtime as the ordinary application.
    pub app: LiveApp,
    /// Application environment that supplies the selected memory capability.
    pub env: Arc<ManagedAppEnv>,
}

impl ManagedLiveApp {
    /// Provision and seal the selected data backing before starting providers.
    ///
    /// # Errors
    ///
    /// Propagates workspace preparation errors and provider initialization failures.
    pub fn new(
        config: AppConfig,
        mode: AppMemoryMode,
        limits: AppMemoryLimits,
    ) -> Result<Self, ManagedStartupError> {
        let workspace = WorkspaceOwner::System(Arc::new(Workspace::prepare(limits, mode)?));
        let env = SharedReservation::reserve();
        let app = LiveApp::new(config).map_err(ManagedStartupError::Provider)?;
        Ok(Self {
            env: env.publish(ManagedAppEnv {
                app: Arc::clone(&app.env),
                workspace,
            }),
            app,
        })
    }

    /// Provision data from the same physical root as residual process memory.
    /// Existing data limits and PreparedReuse/BoundedAllocation behavior retain
    /// their meanings. Global activation precedes opening any runtime providers.
    /// Once activated, the root remains process-owned even if provider startup
    /// later fails; the global allocator can never be replaced or reset.
    ///
    /// # Errors
    ///
    /// Propagates workspace or provider preparation errors and selected program allocator activation failures.
    pub fn new_in_program_memory(
        config: AppConfig,
        mode: AppMemoryMode,
        limits: AppMemoryLimits,
        program: AppProgramMemory,
    ) -> Result<Self, ManagedStartupError> {
        Self::in_program_memory(config, mode, limits, program, None)
    }

    /// Use the caller's cancellation token with the selected data and process root.
    ///
    /// # Errors
    ///
    /// Propagates workspace or provider preparation errors and selected program allocator activation failures.
    pub fn new_in_program_memory_with_cancellation(
        config: AppConfig,
        mode: AppMemoryMode,
        limits: AppMemoryLimits,
        program: AppProgramMemory,
        cancellation: Cancellation,
    ) -> Result<Self, ManagedStartupError> {
        Self::in_program_memory(config, mode, limits, program, Some(cancellation))
    }
    /// Activate and retain the selected process root while constructing managed data workspaces and providers.
    fn in_program_memory(
        config: AppConfig,
        mode: AppMemoryMode,
        limits: AppMemoryLimits,
        mut program: AppProgramMemory,
        cancellation: Option<Cancellation>,
    ) -> Result<Self, ManagedStartupError> {
        let data = program.root.allocator(program.data_region)?;
        let workspace = Workspace::prepare_in(limits, mode, data)?;
        let workspace_owner = program
            .providers
            .get_mut()
            .map_err(|_| MemoryError::MissingRuntimeStorage)?
            .as_mut()
            .and_then(|providers| providers.workspace.take())
            .ok_or(MemoryError::MissingRuntimeStorage)?;
        let workspace = WorkspaceOwner::Regional(workspace_owner.initialize_shared(workspace));
        program
            .activate()
            .map_err(ManagedStartupError::ProgramMemory)?;
        let env = SharedReservation::reserve();
        let app = LiveApp::with_program_authority(config, Some(program), cancellation)
            .map_err(ManagedStartupError::Provider)?;
        Ok(Self {
            env: env.publish(ManagedAppEnv {
                app: Arc::clone(&app.env),
                workspace,
            }),
            app,
        })
    }

    /// Shared data/process root accounting when explicitly supplied by the caller.
    #[must_use]
    pub fn program_memory_report(&self) -> Option<MemoryReport> {
        self.env.app.program.as_ref().map(AppProgramMemory::report)
    }
    /// Residual global traffic through the selected process adapter.
    #[must_use]
    pub fn program_allocator_usage(&self) -> Option<ProgramAllocatorUsage> {
        self.env
            .app
            .program
            .as_ref()
            .map(AppProgramMemory::allocator_usage)
    }

    /// Managed region accounting for the selected application data.
    #[must_use]
    pub fn memory_report(&self) -> MemoryReport {
        self.env.memory().report()
    }

    /// Render a complete terminal outcome into the selected bounded backing.
    ///
    /// # Errors
    ///
    /// Returns the selected output storage or formatting error.
    pub fn format_outcome(
        &self,
        outcome: &Exit<Report, ManagedError>,
    ) -> Result<OutputBytes, OutputMemoryError> {
        self.env
            .workspace
            .output
            .format_outcome(self.env.memory(), outcome)
    }

    /// Render one diagnostic or console message into the selected backing.
    ///
    /// # Errors
    ///
    /// Returns the selected output storage or formatting error.
    pub fn format_message(
        &self,
        message: fmt::Arguments<'_>,
    ) -> Result<OutputBytes, OutputMemoryError> {
        self.env
            .workspace
            .output
            .format_message(self.env.memory(), message)
    }
}

/// Admit an input run and decode samples through the managed input workspace.
fn load_samples(
    storage: &effect::EffectConstruction<AppEnv, ManagedError>,
    owner: Arc<ManagedAppEnv>,
) -> Effect<LoadedSamples, ManagedError, AppEnv> {
    let retain = effect! { retain_construction; storage: storage, };
    effect! {
        storage: storage;
        let owner = Arc::clone(&owner);
        let selected = retain.clone()?;
        let (files, retries, delay) = effect_future! {
            with_env; storage: &selected,
            body: |environment: Arc<AppEnv>, _| async move {
                let retries = environment.retries;
                let delay = environment.retry_delay;
                (environment, retries, delay)
            },
        }?;
        let load_storage = effect! { retain_construction; storage: &selected, }?;
        let input = effect_future! {
            exit_with_context;
            storage: &selected,
            body: move |environment: Arc<AppEnv>, context| {
                let owners = (|| {
                    Ok::<_, MemoryError>((load_storage.try_clone()?, Arc::clone(&files)))
                })().map_err(|error| load_storage.capacity_error(error));
                let owner = Arc::clone(&owner);
                async move {
                    let (storage, files) = match owners {
                        Ok(owners) => owners,
                        Err(error) => return Exit::Fail(error),
                    };
                    let failure = match owner.workspace.input_errors.reserve() {
                        Ok(failure) => failure,
                        Err(error) => return Exit::Fail(storage.capacity_error(error)),
                    };
                    let load = effect_try_blocking! {
                        once;
                        storage: &storage,
                        body: move |cancel: Cancellation| {
                            owner.workspace.input.load(&owner.workspace.memory, &files.files.input, || cancel.is_requested())
                                .map(LoadedSamples::Managed)
                        },
                        on_error: move |error| failure.publish(ManagedAppError::Input(error)),
                    };
                    effect! {
                        run_in_context; context: context, program: load, environment: environment,
                    }.await
                }
            },
        };
        let retry: effect::Schedule<ManagedError, ()> = schedule! {
            storage: &selected,
            state: 0usize,
            step: move |attempt, error: &ManagedError, _, _| {
                let io = error.with(|error| {
                    matches!(error, ManagedAppError::Input(InputLoadError::Io(_)))
                }).unwrap_or(false);
                let next = (*attempt < retries && io).then(|| (delay, attempt + 1));
                Ok(((), next))
            },
        };
        effect_retry! { program: input, storage: &selected, schedule: retry, }?
    }
}

/// Run the ordinary business stages with explicitly bounded input, samples and output.
pub fn managed_application(
    storage: &effect::EffectConstruction<AppEnv, ManagedError>,
    execution: &effect::PreparedScopedExecution<ManagedError>,
) -> Effect<Report, ManagedError, ManagedAppEnv> {
    storage.build_for_environment(|outer| {
        let authority = match (|| storage.capture((storage.try_clone()?, execution.try_clone()?)))() {
            Ok(authority) => authority,
            Err(error) => return Effect::construction_refused(outer, error),
        };
        effect_future! {
            exit_with_context;
            storage: outer,
            body: move |env: Arc<ManagedAppEnv>, context| {
                let authority = authority.try_clone()
                    .map_err(|error| authority.value().0.capacity_error(error));
                async move {
                    let authority = match authority {
                        Ok(authority) => authority,
                        Err(error) => return Exit::Fail(error),
                    };
                    let (storage, execution) = authority.value();
                    let output_storage = effect! { retain_construction; storage: storage, };
                    let output_env = Arc::clone(&env);
                    let program = application_stages(storage, execution, load_samples(storage, Arc::clone(&env)), move |sum| {
                        let output_env = Arc::clone(&output_env);
                        effect! {
                            bind; program: output_storage.clone(),
                            body: move |output_storage| {
                                let output_env = Arc::clone(&output_env);
                                let publish = match SharedValue::<ManagedAppError>::reserve_with_construction(&output_storage) {
                                    Ok(publish) => publish,
                                    Err(error) => return Effect::construction_refused(&output_storage, error),
                                };
                                effect_try_sync! {
                                    once;
                                    storage: &output_storage,
                                    body: move || {
                                        output_env.workspace.output.format_sum(&output_env.workspace.memory, sum).map(StagedOutput::Managed)
                                    },
                                    on_error: move |error| publish(ManagedAppError::Output(error)),
                                }
                            },
                        }
                    });
                    effect! { run_in_context; context: context, program: program, environment: Arc::clone(&env.app), }.await
                }
            },
        }
    })
}

#[cfg(test)]
/// Tests for one-root retention and program-capability admission rules.
mod program_memory_tests {
    use super::*;
    use effect::memory::MemoryPlan;

    /// Region identifier retaining the physical managed-data backing in the fixture root.
    const DATA_BACKING: RegionId = RegionId(84);
    /// Region identifier funding process allocations under the selected program root.
    const PROCESS: RegionId = RegionId(85);
    /// Region identifier funding memory control and metadata storage.
    const METADATA: RegionId = RegionId(86);
    /// Build the finite test root with the requested data allocation policy.
    fn root(policy: MemoryPolicy) -> effect::memory::PreparedMemory<'static> {
        MemoryPlan::new(
            Bytes::new(2 * 1024 * 1024),
            &[
                Partition {
                    id: DATA_BACKING,
                    capacity: Bytes::new(1024 * 1024),
                },
                Partition {
                    id: PROCESS,
                    capacity: Bytes::new(512 * 1024),
                },
                Partition {
                    id: METADATA,
                    capacity: Bytes::new(64 * 1024),
                },
            ],
        )
        .unwrap()
        .policy(policy)
        .alignment(4096)
        .unwrap()
        .metadata(METADATA)
        .unwrap()
        .prepare_in(System)
        .unwrap()
    }
    /// Return the explicit small input and output limits used by managed-memory tests.
    fn limits() -> AppMemoryLimits {
        AppMemoryLimits {
            total_bytes: Bytes::new(256 * 1024),
            input_bytes: NonZeroUsize::new(64).unwrap(),
            output_bytes: NonZeroUsize::new(512).unwrap(),
            samples: NonZeroUsize::new(3).unwrap(),
            runs: NonZeroUsize::new(1).unwrap(),
        }
    }
    #[test]
    /// Verify that nested data policies retain one physical root after parent drop.
    fn nested_data_policies_retain_one_physical_root_after_parent_drop() {
        for mode in [
            AppMemoryMode::PreparedReuse,
            AppMemoryMode::BoundedAllocation,
        ] {
            let root = root(MemoryPolicy::BoundedAllocation).seal();
            let allocator = root.allocator(DATA_BACKING).unwrap();
            let workspace = Workspace::prepare_in(limits(), mode, allocator).unwrap();
            assert_eq!(root.usage(DATA_BACKING).unwrap().active_allocations, 1);
            assert_eq!(
                root.usage(DATA_BACKING).unwrap().active_payload,
                limits().total_bytes
            );
            assert_eq!(root.usage(PROCESS).unwrap().active_allocations, 0);
            assert_eq!(workspace.memory.report().reserved, limits().total_bytes);
            match mode {
                AppMemoryMode::PreparedReuse => assert!(matches!(
                    workspace.memory.allocator(DATA),
                    Err(MemoryError::PreparedOnly)
                )),
                AppMemoryMode::BoundedAllocation => {
                    assert!(workspace.memory.allocator(DATA).is_ok())
                }
            }
            drop(root);
            let output = workspace
                .output
                .format_message(&workspace.memory, format_args!("retained root"))
                .unwrap();
            drop(workspace);
            assert_eq!(output.as_str(), "retained root");
        }
    }
    #[test]
    /// Verify that program capability rejects aliases and prepared only root.
    fn program_capability_rejects_aliases_and_prepared_only_root() {
        /// Global program allocator routing bootstrap and activated process allocations.
        static GLOBAL: ProgramAllocator = ProgramAllocator::new();
        assert!(matches!(
            AppProgramMemory::from_prepared(
                root(MemoryPolicy::BoundedAllocation),
                DATA_BACKING,
                DATA_BACKING,
                &GLOBAL
            ),
            Err(AppProgramMemoryError::AliasedRegions)
        ));
        assert!(matches!(
            AppProgramMemory::from_prepared(
                root(MemoryPolicy::PreparedReuse),
                DATA_BACKING,
                PROCESS,
                &GLOBAL
            ),
            Err(AppProgramMemoryError::Memory(MemoryError::PreparedOnly))
        ));
        let mut program = AppProgramMemory::from_prepared(
            root(MemoryPolicy::BoundedAllocation),
            DATA_BACKING,
            PROCESS,
            &GLOBAL,
        )
        .unwrap();
        assert_eq!(program.report().reserved, Bytes::new(2 * 1024 * 1024));
        assert_eq!(program.allocator_usage().allocation_calls, 0);
        program.activate().unwrap();
        program.activate().unwrap();
        assert_eq!(
            program.allocator_usage().process_reserved,
            Bytes::new(512 * 1024)
        );
        let mut replacement = AppProgramMemory::from_prepared(
            root(MemoryPolicy::BoundedAllocation),
            DATA_BACKING,
            PROCESS,
            &GLOBAL,
        )
        .unwrap();
        assert!(matches!(
            replacement.activate(),
            Err(AppProgramMemoryError::Allocator(
                ProgramAllocatorError::AlreadyActivated
            ))
        ));
    }
}
