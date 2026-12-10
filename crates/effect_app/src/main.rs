//! Native application entry point.

use clap::{Parser, ValueEnum};
use effect::memory::{
    Bytes, MemoryError, MemoryPlan, MemoryPolicy, Partition, ProgramAllocator, RegionAllocator,
    RegionId, StaticBootstrap,
};
use effect::{
    Console, ConsoleChannel, Effect, Exit, HasCancellation, LogLevel, SharedValue, StandardConsole,
};
use effect_app::{
    AppConfig, AppMemoryLimits, AppMemoryMode, AppProgramMemory, AppProgramMemoryError, Files,
    LiveApp, ManagedLiveApp, ManagedStartupError, OutputMemoryError, Report, application,
    managed_application, try_describe,
};
use futures_util::future::{Either, select};
use std::fmt;
use std::num::NonZeroUsize;
use std::path::PathBuf;
use std::pin::pin;
use std::process::ExitCode;
use std::sync::Arc;
use std::time::Duration;
// Fixed binary bootstrap capability, including pre-main Rust allocations. Its
// complete object size (not just payload) is charged to --program-memory-bytes.
/// Finite byte allowance for startup before the process allocator is activated.
const BOOTSTRAP_BYTES: usize = 256 * 1024;
/// Static finite backing used during program bootstrap allocation.
static BOOTSTRAP: StaticBootstrap<BOOTSTRAP_BYTES> = StaticBootstrap::new();
#[global_allocator]
/// Global program allocator routing bootstrap and activated process allocations.
static GLOBAL: ProgramAllocator = ProgramAllocator::with_bootstrap(&BOOTSTRAP);
// This binary supports global requests through the bootstrap's alignment bound.
/// Alignment required by the program allocator backing and root layouts.
const PROGRAM_ALIGNMENT: usize = 4096;
/// Region identifier funding memory control and metadata storage.
const ROOT_CONTROL: RegionId = RegionId::named("application.root.control");
/// Region identifier selected for the managed application data budget.
const ROOT_DATA: RegionId = RegionId::named("application.root.data");
/// Region identifier funding process allocations under the selected program root.
const ROOT_PROCESS: RegionId = RegionId::named("application.root.process");

/// One startup selection over the existing scope and interpreter engines.
/// Pool counts below are this binary's composition-root partitioning, charged
/// to `ROOT_PROCESS` inside the selected whole-program total. They do not replace
/// the CLI's provider admission, worker, retry, or data limits; preparation can
/// refuse when the caller's remaining process budget cannot fund these pools.
struct ScopeFunding<E: Send + 'static> {
    /// Prepared construction or payload backing selected for this operation.
    storage: effect::EffectConstruction<effect_app::AppEnv, SharedValue<E>>,
    /// Prepared execution storage retained through operation settlement.
    execution: effect::PreparedScopedExecution<SharedValue<E>>,
    /// Prepared frame pools retained for runtime execution and cleanup.
    frames: effect::memory::RunFrames,
}
impl<E: From<effect_app::AppError> + Send + 'static> ScopeFunding<E> {
    /// Provision the selected typed backing and control storage before publishing the adapter.
    fn prepare(memory: &effect::memory::PreparedMemory<'static>) -> Result<Self, MemoryError> {
        let region = ROOT_PROCESS;
        let layout = std::alloc::Layout::from_size_align(8192, 64)
            .map_err(|_| MemoryError::InvalidLayout)?;
        let recipes = memory.frames(region, 32, layout)?;
        let groups = NonZeroUsize::MIN.saturating_add(31);
        let frames = effect::memory::RunFrames::new(
            memory.frames(region, 256, layout)?,
            memory.frames(region, 128, layout)?,
        )?
        .with_cancellation(memory, region, 32, 32)?
        .with_child_cancellation_groups(memory, region, 32, 32, groups, groups)?;
        let scopes = effect::effect_scope! { prepare_pool;
            memory: memory, metadata: region, scopes: 2,
            limits: effect::PreparedScopeLimits { finalizers: 8, segments: 0 },
            callbacks: memory.frames(region, 32, layout)?,
            cleanup: effect::PreparedCleanupConfig::new(
                effect::PreparedCleanupPool::prepare(memory, region, 24, 8)?,
                memory.frames(region, 24, effect::PreparedCleanupPool::<SharedValue<E>>::frame_layout())?,
            ),
            panic_diagnostics: effect::PreparedPanicPool::prepare(memory, region, effect::PreparedPanicConfig {
                slots: 16, bytes_per_message: Bytes::new(256), overflow: effect::PanicMessageOverflow::Utf8Prefix,
            })?,
        }?;
        let execution =
            effect::effect_scope! { prepare_execution; scopes: &scopes, frames: &frames, }?;
        let storage = effect::effect! { construction; pool: &recipes, on_capacity: |error| SharedValue::new(E::from(effect_app::AppError::Memory(error))), }?;
        Ok(Self {
            storage,
            execution,
            frames,
        })
    }
}
/// Command-line selection of ordinary or explicitly prepared scope execution.
enum ScopeSelection {
    /// Use the ordinary system-backed representation retained here.
    System(
        #[doc = "Original typed cause retained for this failure."]
        ScopeFunding<effect_app::AppError>,
    ),
    /// Use the managed data or scope backing retained by this variant.
    Managed(
        #[doc = "Original typed cause retained for this failure."]
        ScopeFunding<effect_app::ManagedAppError>,
    ),
}

#[derive(Clone, Copy, ValueEnum)]
/// Command-line choices for the minimum emitted log level.
enum Verbosity {
    /// Emit debug-level and higher application logs.
    Debug,
    /// Emit informational and higher application logs.
    Info,
    /// Emit warning-level and higher application logs.
    Warn,
    /// Emit only error-level application logs.
    Error,
}
#[derive(Clone, Copy, ValueEnum)]
/// Command-line choices for behavior when diagnostics reach capacity.
enum Overflow {
    /// Retire the oldest diagnostic to admit the arriving diagnostic.
    DiscardOldest,
    /// Discard the arriving diagnostic when retained capacity is full.
    DiscardNewest,
}

#[derive(Clone, Copy, ValueEnum)]
/// Command-line choice of system allocation or a managed data memory policy.
enum MemoryMode {
    /// Use the ordinary system-backed representation retained here.
    System,
    /// Use bounded per-operation allocation for managed data.
    BoundedAllocation,
    /// Reuse preprovisioned managed data backing between operations.
    PreparedReuse,
}
#[derive(Parser)]
/// Required file paths, worker counts, admission bounds, and application
/// policies. No runtime or retry count is inferred from hidden defaults.
struct Arguments {
    #[arg(long)]
    /// Configured input path or retained input-memory workspace.
    input: PathBuf,
    #[arg(long)]
    /// Configured final output path or retained output-memory workspace.
    output: PathBuf,
    #[arg(long)]
    /// Configured staging path or shared shutdown-publication state.
    staging: PathBuf,
    #[arg(long)]
    /// Configured number of asynchronous runtime workers.
    async_workers: NonZeroUsize,
    #[arg(long)]
    /// Configured number of Rayon CPU workers.
    cpu_workers: NonZeroUsize,
    #[arg(long)]
    /// Configured upper bound on native blocking workers.
    blocking_workers: NonZeroUsize,
    #[arg(long)]
    /// Configured maximum concurrently admitted asynchronous tasks.
    task_admission: NonZeroUsize,
    #[arg(long)]
    /// Configured maximum concurrently admitted CPU jobs.
    cpu_admission: NonZeroUsize,
    #[arg(long)]
    /// Configured maximum concurrently admitted blocking jobs.
    blocking_admission: NonZeroUsize,
    #[arg(long)]
    /// Configured bound on retained telemetry and diagnostic events.
    telemetry_capacity: NonZeroUsize,
    #[arg(long)]
    /// Configured bound on concurrently retained metadata entries.
    metadata_capacity: NonZeroUsize,
    #[arg(long)]
    /// Configured policy for telemetry events arriving at full diagnostic capacity.
    diagnostic_overflow: Overflow,
    #[arg(long)]
    /// Configured metadata cache lifetime in milliseconds.
    metadata_ttl_millis: u64,
    #[arg(long)]
    /// Configured number of retries following the initial application attempt.
    retries: usize,
    #[arg(long)]
    /// Configured delay between application retry attempts in milliseconds.
    retry_delay_millis: u64,
    #[arg(long)]
    /// Configured minimum application logging level.
    log_level: Verbosity,
    /// Application data storage policy. The normal system path is the default.
    #[arg(long, value_enum, default_value = "system")]
    memory_mode: MemoryMode,
    /// Whole-program backing plus the full static bootstrap and global adapter.
    /// Residual process allocations receive the remainder after data and metadata.
    #[arg(long)]
    program_memory_bytes: NonZeroUsize,
    /// Managed DATA backing, including its metadata and padding, in bytes.
    #[arg(long)]
    memory_bytes: Option<NonZeroUsize>,
    /// Maximum accepted file size in bytes.
    #[arg(long)]
    input_bytes: Option<NonZeroUsize>,
    /// Byte capacity of each staged or console message.
    #[arg(long)]
    output_bytes: Option<NonZeroUsize>,
    /// Maximum decoded samples per application run.
    #[arg(long)]
    samples: Option<NonZeroUsize>,
    /// Number of data workspaces to provision.
    #[arg(long)]
    memory_runs: Option<NonZeroUsize>,
}

/// Command-line, memory setup, or console failure returned by the executable boundary.
enum CliError {
    /// Command-line configuration failed validation.
    Configuration(
        #[doc = "Static validation detail identifying the rejected configuration or input shape."]
        &'static str,
    ),
    /// Native provider construction or command admission failed.
    Provider(#[doc = "Original typed cause retained for this failure."] effect::Defect),
    /// Managed application provider or workspace construction failed.
    ManagedStartup(#[doc = "Original typed cause retained for this failure."] ManagedStartupError),
    /// Bounded terminal or application-output formatting failed.
    Output(#[doc = "Original typed cause retained for this failure."] OutputMemoryError),
    /// Physical storage preparation or admission failed.
    Memory(#[doc = "Original typed cause retained for this failure."] MemoryError),
    /// Program-root preparation or activation failed.
    ProgramMemory(#[doc = "Original typed cause retained for this failure."] AppProgramMemoryError),
}

impl fmt::Debug for CliError {
    /// Format this adapter value while preserving its retained diagnostic and ownership state.
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Configuration(message) => formatter.write_str(message),
            Self::Provider(error) => fmt::Debug::fmt(error, formatter),
            Self::ManagedStartup(error) => fmt::Debug::fmt(error, formatter),
            Self::Output(error) => fmt::Debug::fmt(error, formatter),
            Self::Memory(error) => fmt::Debug::fmt(error, formatter),
            Self::ProgramMemory(error) => fmt::Debug::fmt(error, formatter),
        }
    }
}

impl Arguments {
    /// Validate managed-data options and produce their explicit memory mode and capacity limits.
    fn managed_memory(&self) -> Result<Option<(AppMemoryMode, AppMemoryLimits)>, CliError> {
        let mode = match self.memory_mode {
            MemoryMode::BoundedAllocation => AppMemoryMode::BoundedAllocation,
            MemoryMode::PreparedReuse => AppMemoryMode::PreparedReuse,
            MemoryMode::System => {
                if self.memory_bytes.is_some()
                    || self.input_bytes.is_some()
                    || self.output_bytes.is_some()
                    || self.samples.is_some()
                    || self.memory_runs.is_some()
                {
                    return Err(CliError::Configuration(
                        "Managed limits require --memory-mode bounded-allocation or prepared-reuse",
                    ));
                }
                return Ok(None);
            }
        };
        let total = self.memory_bytes.ok_or(CliError::Configuration(
            "Managed memory requires --memory-bytes",
        ))?;
        Ok(Some((
            mode,
            AppMemoryLimits {
                total_bytes: Bytes::new(total.get()),
                input_bytes: self.input_bytes.ok_or(CliError::Configuration(
                    "Managed memory requires --input-bytes",
                ))?,
                output_bytes: self.output_bytes.ok_or(CliError::Configuration(
                    "Managed memory requires --output-bytes",
                ))?,
                samples: self
                    .samples
                    .ok_or(CliError::Configuration("Managed memory requires --samples"))?,
                runs: self.memory_runs.ok_or(CliError::Configuration(
                    "Managed memory requires --memory-runs",
                ))?,
            },
        )))
    }
}

/// Parse a nonzero decimal byte count for a command-line memory bound.
fn positive_bytes(value: &str) -> Result<usize, CliError> {
    value
        .parse::<NonZeroUsize>()
        .map(NonZeroUsize::get)
        .map_err(|_| CliError::Configuration("Memory byte counts must be positive integers"))
}
/// Round the requested byte bound to the allocator alignment with checked arithmetic.
fn aligned(value: usize) -> Result<usize, CliError> {
    value
        .checked_add(PROGRAM_ALIGNMENT - 1)
        .map(|value| value & !(PROGRAM_ALIGNMENT - 1))
        .ok_or(CliError::Memory(MemoryError::ArithmeticOverflow))
}
/// Inspect only startup byte capabilities before invoking Clap. Argument owners
/// and any Rust pre-main allocations use the bounded static bootstrap; no System
/// global fallback exists. Clap validates the complete grammar after activation.
fn startup_memory() -> Result<Option<(AppProgramMemory, usize, ScopeSelection)>, CliError> {
    let mut arguments = std::env::args_os().skip(1);
    let mut total = None;
    let mut data = 0;
    while let Some(argument) = arguments.next() {
        let Some(argument) = argument.to_str() else {
            continue;
        };
        if argument == "--" {
            break;
        }
        if let Some(value) = argument.strip_prefix("--program-memory-bytes=") {
            total = Some(positive_bytes(value)?);
        } else if argument == "--program-memory-bytes" {
            let value = arguments.next().ok_or(CliError::Configuration(
                "Missing --program-memory-bytes value",
            ))?;
            total = Some(positive_bytes(value.to_str().ok_or(
                CliError::Configuration("Invalid program memory byte count"),
            )?)?);
        } else if let Some(value) = argument.strip_prefix("--memory-bytes=") {
            data = positive_bytes(value)?;
        } else if argument == "--memory-bytes" {
            let value = arguments
                .next()
                .ok_or(CliError::Configuration("Missing --memory-bytes value"))?;
            data = positive_bytes(
                value
                    .to_str()
                    .ok_or(CliError::Configuration("Invalid data memory byte count"))?,
            )?;
        }
    }
    let Some(total) = total else {
        return Ok(None);
    };
    prepare_program_memory(total, data).map(Some)
}

/// The exact root provisioning path shared by startup and its focused test.
fn prepare_program_memory(
    total: usize,
    data: usize,
) -> Result<(AppProgramMemory, usize, ScopeSelection), CliError> {
    let statics = std::mem::size_of::<StaticBootstrap<BOOTSTRAP_BYTES>>()
        .checked_add(std::mem::size_of::<ProgramAllocator>())
        .ok_or(CliError::Memory(MemoryError::ArithmeticOverflow))?;
    let backing =
        total
            .checked_sub(statics)
            .ok_or(CliError::Memory(MemoryError::BudgetExceeded {
                required: Bytes::new(statics),
                available: Bytes::new(total),
            }))?;
    let data_capacity = if data == 0 {
        0
    } else {
        let partitions = [Partition {
            id: ROOT_DATA,
            capacity: Bytes::new(data),
        }];
        let child = MemoryPlan::new(Bytes::new(data), &partitions)
            .map_err(CliError::Memory)?
            .metadata(ROOT_DATA)
            .map_err(CliError::Memory)?;
        let layout = child
            .allocation_layout_in::<RegionAllocator<'static>>()
            .map_err(CliError::Memory)?;
        aligned(
            RegionAllocator::fresh_partition_capacity(layout)
                .map_err(CliError::Memory)?
                .get(),
        )?
    };
    let mut partitions = [
        Partition {
            id: ROOT_CONTROL,
            capacity: Bytes::new(0),
        },
        Partition {
            id: ROOT_DATA,
            capacity: Bytes::new(data_capacity),
        },
        Partition {
            id: ROOT_PROCESS,
            capacity: Bytes::new(0),
        },
    ];
    let shape = MemoryPlan::new(Bytes::new(backing), &partitions).map_err(CliError::Memory)?;
    let control = aligned(
        shape
            .control_layout_in::<std::alloc::System>()
            .map_err(CliError::Memory)?
            .size(),
    )?;
    let reserved = control
        .checked_add(data_capacity)
        .ok_or(CliError::Memory(MemoryError::ArithmeticOverflow))?;
    let process =
        backing
            .checked_sub(reserved)
            .ok_or(CliError::Memory(MemoryError::BudgetExceeded {
                required: Bytes::new(statics)
                    .checked_add(Bytes::new(reserved))
                    .map_err(CliError::Memory)?,
                available: Bytes::new(total),
            }))?;
    if process == 0 {
        return Err(CliError::Configuration(
            "Whole-program total leaves no process allocation allowance",
        ));
    }
    partitions[0].capacity = Bytes::new(control);
    partitions[2].capacity = Bytes::new(process);
    let root = MemoryPlan::new(Bytes::new(backing), &partitions)
        .map_err(CliError::Memory)?
        .policy(MemoryPolicy::BoundedAllocation)
        .alignment(PROGRAM_ALIGNMENT)
        .map_err(CliError::Memory)?
        .metadata(ROOT_CONTROL)
        .map_err(CliError::Memory)?
        // One explicitly owned root allocation; all subsequent data/process
        // backing comes from this same root. This is not a global fallback.
        .prepare_in(std::alloc::System)
        .map_err(CliError::Memory)?;
    let scopes = if data == 0 {
        ScopeSelection::System(ScopeFunding::prepare(&root).map_err(CliError::Memory)?)
    } else {
        ScopeSelection::Managed(ScopeFunding::prepare(&root).map_err(CliError::Memory)?)
    };
    let mut program = AppProgramMemory::from_prepared(root, ROOT_DATA, ROOT_PROCESS, &GLOBAL)
        .map_err(CliError::ProgramMemory)?;
    program.activate().map_err(CliError::ProgramMemory)?;
    Ok((program, total, scopes))
}

/// Parse configuration, run the application, request cancellation on Ctrl-C,
/// drain accepted work, then print the terminal outcome and diagnostics.
fn main() -> Result<ExitCode, CliError> {
    let Some((program, selected_total, scopes)) = startup_memory()? else {
        // Preserve Clap's help and missing-required-argument behavior. This path
        // starts no providers and remains bounded by the static bootstrap.
        let _ = Arguments::parse();
        return Err(CliError::Configuration("Missing --program-memory-bytes"));
    };
    let args = Arguments::parse();
    if args.program_memory_bytes.get() != selected_total {
        return Err(CliError::Configuration(
            "Program memory selection changed during argument parsing",
        ));
    }
    if args.input == args.staging || args.output == args.staging || args.input == args.output {
        return Err(CliError::Configuration(
            "Input, output, and staging paths must be distinct",
        ));
    }
    let memory = args.managed_memory()?;
    let config = app_config(args);
    let succeeded = if let Some((mode, limits)) = memory {
        let ScopeSelection::Managed(scopes) = scopes else {
            return Err(CliError::Configuration(
                "Scope storage does not match the selected data policy",
            ));
        };
        let cancellation = scopes
            .frames
            .reserve_cancellation()
            .map_err(CliError::Memory)?;
        let app = ManagedLiveApp::new_in_program_memory_with_cancellation(
            config,
            mode,
            limits,
            program,
            cancellation,
        )
        .map_err(CliError::ManagedStartup)?;
        let outcome = run_application(
            &app.app,
            Arc::clone(&app.env),
            managed_application(&scopes.storage, &scopes.execution),
            scopes.frames.try_clone().map_err(CliError::Memory)?,
        )?;
        let succeeded = matches!(outcome, Exit::Success(_));
        let text = app.format_outcome(&outcome).map_err(CliError::Output)?;
        write_console(ConsoleChannel::Output, text.as_str())?;
        drop(text);
        for diagnostic in app.app.diagnostics.drain() {
            let text = app
                .format_message(format_args!("{diagnostic:?}"))
                .map_err(CliError::Output)?;
            write_console(ConsoleChannel::Error, text.as_str())?;
        }
        succeeded
    } else {
        let ScopeSelection::System(scopes) = scopes else {
            return Err(CliError::Configuration(
                "Scope storage does not match the selected data policy",
            ));
        };
        let cancellation = scopes
            .frames
            .reserve_cancellation()
            .map_err(CliError::Memory)?;
        let app = LiveApp::new_in_program_memory_with_cancellation(config, program, cancellation)
            .map_err(CliError::ManagedStartup)?;
        let outcome = run_application(
            &app,
            Arc::clone(&app.env),
            application(&scopes.storage, &scopes.execution),
            scopes.frames.try_clone().map_err(CliError::Memory)?,
        )?;
        let succeeded = matches!(outcome, Exit::Success(_));
        match outcome {
            Exit::Success(report) => StandardConsole.write_fmt(
                ConsoleChannel::Output,
                format_args!("sum={} input_bytes={}", report.sum, report.input_bytes),
            ),
            Exit::Die(defect) => {
                StandardConsole.write_fmt(ConsoleChannel::Output, format_args!("{defect:?}"))
            }
            Exit::Interrupted => {
                StandardConsole.write(ConsoleChannel::Output, stringify!(Interrupted))
            }
            failure @ (Exit::Fail(_) | Exit::FinalizationFailed(_)) => {
                let text = try_describe(failure).map_err(CliError::Output)?;
                StandardConsole.write(ConsoleChannel::Output, &text)
            }
        }
        .map_err(CliError::Provider)?;
        for diagnostic in app.diagnostics.drain() {
            StandardConsole
                .write_fmt(ConsoleChannel::Error, format_args!("{diagnostic:?}"))
                .map_err(CliError::Provider)?;
        }
        succeeded
    };
    Ok(if succeeded {
        ExitCode::SUCCESS
    } else {
        ExitCode::FAILURE
    })
}

/// Translate parsed command-line values into explicit application provider and file policies.
fn app_config(args: Arguments) -> AppConfig {
    AppConfig {
        files: Files {
            input: args.input,
            output: args.output,
            staging: args.staging,
        },
        async_workers: args.async_workers,
        cpu_workers: args.cpu_workers,
        blocking_workers: args.blocking_workers,
        task_admission: args.task_admission,
        cpu_admission: args.cpu_admission,
        blocking_admission: args.blocking_admission,
        telemetry_capacity: args.telemetry_capacity,
        diagnostic_overflow: match args.diagnostic_overflow {
            Overflow::DiscardOldest => effect::DiagnosticOverflow::DiscardOldest,
            Overflow::DiscardNewest => effect::DiagnosticOverflow::DiscardNewest,
        },
        metadata_capacity: args.metadata_capacity,
        metadata_ttl: Duration::from_millis(args.metadata_ttl_millis),
        retries: args.retries,
        retry_delay: Duration::from_millis(args.retry_delay_millis),
        log_level: match args.log_level {
            Verbosity::Debug => LogLevel::Debug,
            Verbosity::Info => LogLevel::Info,
            Verbosity::Warn => LogLevel::Warn,
            Verbosity::Error => LogLevel::Error,
        },
    }
}

/// Write rendered application output to the selected console channel.
fn write_console(channel: ConsoleChannel, text: &str) -> Result<(), CliError> {
    StandardConsole
        .write(channel, text)
        .map_err(CliError::Provider)
}

/// Execute the application with the selected scope implementation and convert its exit to terminal output.
fn run_application<E: Send + 'static, R: HasCancellation + Send + Sync + 'static>(
    app: &LiveApp,
    environment: Arc<R>,
    program: Effect<Report, SharedValue<E>, R>,
    frames: effect::memory::RunFrames,
) -> Result<Exit<Report, SharedValue<E>>, CliError> {
    app.runtime.block_on(async move {
        let run = pin!(program.run_cancellable_with_frames(environment, frames));
        let signal = pin!(tokio::signal::ctrl_c());
        let outcome = match select(run, signal).await {
            Either::Left((outcome, _)) => outcome,
            Either::Right((signal, remaining)) => {
                if let Err(error) = signal {
                    app.diagnostics.record(effect::Defect::from_io(error));
                }
                let _ = app.env.cancellation.request();
                remaining.await
            }
        };
        app.drain().await.map_err(CliError::Memory)?;
        Ok(outcome)
    })
}

#[cfg(test)]
/// Executable startup tests covering whole-program memory accounting and argument parsing.
mod startup_tests {
    use super::*;

    #[test]
    /// Verify that normal binary adapter accounts bootstrap then routes clap to process.
    fn normal_binary_adapter_accounts_bootstrap_then_routes_clap_to_process() -> Result<(), CliError>
    {
        let before = GLOBAL.usage();
        assert_eq!(
            before.bootstrap_reserved.get(),
            std::mem::size_of::<StaticBootstrap<BOOTSTRAP_BYTES>>()
        );
        assert!(
            before.bootstrap.allocation_calls > 0,
            "the real Rust test harness starts on this binary's bootstrap"
        );
        assert_eq!(before.process_reserved.get(), 0);
        assert!(matches!(
            prepare_program_memory(1, 0),
            Err(CliError::Memory(MemoryError::BudgetExceeded { .. }))
        ));
        assert_eq!(GLOBAL.usage().process_reserved.get(), 0);
        let (mut program, total, _scopes) =
            prepare_program_memory(32 * 1024 * 1024, 2 * 1024 * 1024)?;
        let root = program.memory();
        let statics = std::mem::size_of::<StaticBootstrap<BOOTSTRAP_BYTES>>()
            + std::mem::size_of::<ProgramAllocator>();
        assert_eq!(root.report().reserved.get() + statics, total);
        let partitions = root
            .usage(ROOT_CONTROL)
            .map_err(CliError::Memory)?
            .reserved
            .get()
            + root
                .usage(ROOT_DATA)
                .map_err(CliError::Memory)?
                .reserved
                .get()
            + root
                .usage(ROOT_PROCESS)
                .map_err(CliError::Memory)?
                .reserved
                .get();
        assert_eq!(partitions, root.report().reserved.get());
        let activated = GLOBAL.usage();
        let args = Arguments::try_parse_from([
            "effect-app",
            "--program-memory-bytes",
            "33554432",
            "--input",
            "input",
            "--output",
            "output",
            "--staging",
            "staging",
            "--async-workers",
            "1",
            "--cpu-workers",
            "1",
            "--blocking-workers",
            "1",
            "--task-admission",
            "8",
            "--cpu-admission",
            "4",
            "--blocking-admission",
            "4",
            "--telemetry-capacity",
            "8",
            "--metadata-capacity",
            "2",
            "--diagnostic-overflow",
            "discard-oldest",
            "--metadata-ttl-millis",
            "1000",
            "--retries",
            "0",
            "--retry-delay-millis",
            "0",
            "--log-level",
            "error",
        ])
        .map_err(|_| CliError::Configuration("valid test CLI was rejected"))?;
        assert_eq!(args.program_memory_bytes.get(), total);
        let parsed = GLOBAL.usage();
        assert!(parsed.process.allocation_calls > activated.process.allocation_calls);
        assert_eq!(
            parsed.bootstrap.allocation_calls,
            activated.bootstrap.allocation_calls
        );
        assert_eq!(parsed.refused_calls, 0);
        program.activate().map_err(CliError::ProgramMemory)?;
        eprintln!(
            "CLI allocator observation: bootstrap_reserved={} preactivation_peak={} bootstrap_calls={} bootstrap_live={} process_reserved={} clap_process_calls={} refused={}",
            before.bootstrap_reserved.get(),
            activated.high_water_payload.get(),
            activated.bootstrap.allocation_calls,
            activated.bootstrap.live_payload.get(),
            parsed.process_reserved.get(),
            parsed.process.allocation_calls - activated.process.allocation_calls,
            parsed.refused_calls
        );
        Ok(())
    }
}
