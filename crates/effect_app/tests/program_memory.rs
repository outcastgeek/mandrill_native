//! Final-linkage root routing through actual application providers and shutdown.
use effect::memory::{
    Bytes, MemoryPlan, MemoryPolicy, Partition, ProgramAllocator, RegionId, StaticBootstrap,
};
use effect::{DiagnosticOverflow, Exit, LogLevel, SharedValue};
use effect_app::{
    AppConfig, AppError, AppMemoryLimits, AppMemoryMode, AppProgramMemory, Files, InputLoadError,
    ManagedAppError, ManagedLiveApp, managed_application,
};
use std::alloc::Layout;
use std::io::Write;
use std::num::NonZeroUsize;
use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;

// Test-harness startup precedes the test. Its bounded bootstrap is part of this
// caller-selected 32MiB program budget, including both allocator object sizes.
#[path = "support/scopes.rs"]
/// Shared prepared scope funding used by the integration-test environment.
mod scope_memory;
/// Finite whole-program allocation budget selected by the integration fixture.
const PROGRAM_BYTES: usize = 32 * 1024 * 1024;
/// Finite byte allowance for startup before the process allocator is activated.
const BOOTSTRAP_BYTES: usize = 8 * 1024 * 1024;
/// Static backing size covering the fixture’s configured memory regions.
const BACKING_BYTES: usize = PROGRAM_BYTES
    - std::mem::size_of::<StaticBootstrap<BOOTSTRAP_BYTES>>()
    - std::mem::size_of::<ProgramAllocator>();
/// Static finite backing used during program bootstrap allocation.
static BOOTSTRAP: StaticBootstrap<BOOTSTRAP_BYTES> = StaticBootstrap::new();
#[global_allocator]
/// Global program allocator routing bootstrap and activated process allocations.
static GLOBAL: ProgramAllocator = ProgramAllocator::with_bootstrap(&BOOTSTRAP);
/// Aligned static backing retained for the integration fixture’s whole-program root.
static mut BACKING: [std::mem::MaybeUninit<u8>; BACKING_BYTES] =
    [std::mem::MaybeUninit::uninit(); BACKING_BYTES];
/// Region identifier used for managed application data fixtures.
const DATA: RegionId = RegionId(91);
/// Region identifier funding process allocations under the selected program root.
const PROCESS: RegionId = RegionId(92);
/// Region identifier funding memory control and metadata storage.
const CONTROL: RegionId = RegionId(93);
/// Convert a nonzero fixture capacity into its typed representation.
const fn nz(value: usize) -> NonZeroUsize {
    match NonZeroUsize::new(value) {
        Some(nonzero) => nonzero,
        None => NonZeroUsize::MIN,
    }
}
/// Temporary directory owner removed when the integration scenario ends.
struct Directory(
    #[doc = "Temporary fixture path removed when its directory owner is dropped."] PathBuf,
);
impl Directory {
    /// Construct the configured local fixture or adapter with its required retained resources.
    fn new() -> std::io::Result<Self> {
        let mut bytes = [0; 64];
        let mut name = std::io::Cursor::new(&mut bytes[..]);
        write!(name, "effect-app-program-root-{}", std::process::id())?;
        let length = usize::try_from(name.position())
            .map_err(|_| std::io::Error::other("directory name length overflow"))?;
        let slice = bytes
            .get(..length)
            .ok_or_else(|| std::io::Error::other("directory name slice out of bounds"))?;
        let name = std::str::from_utf8(slice).map_err(std::io::Error::other)?;
        let path = std::env::temp_dir().join(name);
        std::fs::create_dir(&path)?;
        Ok(Self(path))
    }
}
impl Drop for Directory {
    /// Retire this owner’s resources, releasing retained payloads when their last owner leaves.
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

#[test]
#[allow(clippy::too_many_lines)]
/// Verify that actual application providers run and shutdown share the configured root.
fn actual_application_providers_run_and_shutdown_share_the_configured_root()
-> Result<(), Box<dyn std::error::Error>> {
    let partitions = [
        Partition {
            id: DATA,
            capacity: Bytes::new(8 * 1024 * 1024),
        },
        Partition {
            id: PROCESS,
            capacity: Bytes::new(12 * 1024 * 1024),
        },
        Partition {
            id: CONTROL,
            capacity: Bytes::new(512 * 1024),
        },
    ];
    let plan = MemoryPlan::new(Bytes::new(BACKING_BYTES), &partitions)?
        .policy(MemoryPolicy::BoundedAllocation)
        .alignment(4096)?
        .metadata(CONTROL)?;
    // SAFETY: this is the only test in this final linkage domain. The backing is
    // borrowed exactly once and retained permanently by GLOBAL after activation.
    let backing = unsafe {
        std::slice::from_raw_parts_mut(
            std::ptr::addr_of_mut!(BACKING).cast::<std::mem::MaybeUninit<u8>>(),
            BACKING_BYTES,
        )
    };
    let root = plan.prepare_borrowed(backing)?;
    let scopes =
        scope_memory::ScopeMemory::<effect_app::ManagedAppError>::prepare_in(&root, PROCESS)?;
    let single_recipe = root.frames(PROCESS, 1, Layout::from_size_align(8192, 64)?)?;
    let limited = effect::effect! {
        construction;
        pool: &single_recipe,
        on_capacity: |error| SharedValue::new(ManagedAppError::from(AppError::Memory(error))),
    }?;
    let program = AppProgramMemory::from_prepared(root, DATA, PROCESS, &GLOBAL)?;
    let observer = program.memory().try_clone()?;
    let directory = Directory::new()?;
    let files = Files {
        input: directory.0.join("input.json"),
        output: directory.0.join("output"),
        staging: directory.0.join("staging"),
    };
    let exact = br#"{"samples":[10,20,-24]}"#;
    let config = AppConfig {
        files,
        async_workers: nz(2),
        cpu_workers: nz(1),
        blocking_workers: nz(1),
        task_admission: nz(8),
        cpu_admission: nz(4),
        blocking_admission: nz(4),
        telemetry_capacity: nz(8),
        diagnostic_overflow: DiagnosticOverflow::DiscardOldest,
        metadata_capacity: nz(2),
        metadata_ttl: Duration::from_secs(1),
        retries: 1,
        retry_delay: Duration::from_millis(1),
        log_level: LogLevel::Error,
    };
    let limits = AppMemoryLimits {
        total_bytes: Bytes::new(2 * 1024 * 1024),
        input_bytes: nz(exact.len()),
        output_bytes: nz(1024),
        samples: nz(3),
        runs: nz(1),
    };
    let app = ManagedLiveApp::new_in_program_memory_with_cancellation(
        config,
        AppMemoryMode::PreparedReuse,
        limits,
        program,
        scopes.frames.reserve_cancellation()?,
    )?;
    assert!(matches!(
        &app.app.runtime,
        effect_tokio::RuntimeOwner::Regional(_)
    ));
    assert_eq!(app.memory_report().reserved, limits.total_bytes);
    let report = app
        .program_memory_report()
        .ok_or("missing program memory report")?;
    assert_eq!(report.reserved, Bytes::new(BACKING_BYTES));
    assert_eq!(observer.usage(DATA)?.active_allocations, 1);
    let usage = app
        .program_allocator_usage()
        .ok_or("missing program allocator usage")?;
    assert!(usage.process.allocation_calls > 0);
    let refused = managed_application(&limited, &scopes.execution);
    drop(single_recipe.reserve::<()>()?);
    let outcome = app.app.runtime.block_on(
        refused.run_cancellable_with_frames(Arc::clone(&app.env), scopes.frames.try_clone()?),
    );
    let Exit::Fail(error) = outcome else {
        return Err("expected typed construction refusal for the unfunded outer recipe".into());
    };
    assert!(matches!(
        error.with(|error| matches!(
            error,
            ManagedAppError::Application(AppError::Memory(effect::memory::MemoryError::NoSlot))
        )),
        Ok(true)
    ));
    assert!(!app.app.env.files.output.exists());
    assert!(!app.app.env.files.staging.exists());

    let missing = managed_application(&scopes.storage, &scopes.execution);
    let outcome = app.app.runtime.block_on(
        missing.run_cancellable_with_frames(Arc::clone(&app.env), scopes.frames.try_clone()?),
    );
    let Exit::Fail(error) = outcome else {
        return Err("expected the managed retry to return its input failure".into());
    };
    assert!(matches!(
        error.with(|error| matches!(
            error,
            ManagedAppError::Input(InputLoadError::Io(error))
                if error.kind() == std::io::ErrorKind::NotFound
        )),
        Ok(true)
    ));
    assert!(!app.app.env.files.output.exists());
    assert!(!app.app.env.files.staging.exists());
    // The retained input failure owns one data-arena value. Retire it
    // before measuring the independent retained output below.
    drop(error);
    drop(missing);

    std::fs::write(&app.app.env.files.input, exact)?;
    let frames = scopes.frames.try_clone()?;
    let outcome = app.app.runtime.block_on(async {
        let outcome = managed_application(&scopes.storage, &scopes.execution)
            .run_cancellable_with_frames(Arc::clone(&app.env), frames)
            .await;
        app.app.drain().await.map(|()| outcome)
    })?;
    assert!(
        matches!(outcome, Exit::Success(report) if report.sum == 6 && report.input_bytes == exact.len() as u64)
    );
    assert_eq!(std::fs::read(&app.app.env.files.output)?, b"6\n");
    assert!(!app.app.env.files.staging.exists());
    let output = app.format_message(format_args!("retained output after shutdown"))?;
    drop(app);
    assert_eq!(output.as_str(), "retained output after shutdown");
    assert_eq!(observer.usage(DATA)?.active_allocations, 1);
    drop(output);
    assert_eq!(observer.usage(DATA)?.active_allocations, 0);
    let usage = GLOBAL.usage();
    assert!(
        usage.bootstrap.allocation_calls > 0,
        "pre-activation traffic must be visible"
    );
    assert!(
        usage.process.allocation_calls > 0,
        "runtime/global controls must use process region"
    );
    assert_eq!(usage.bootstrap.refused_calls, 0);
    assert_eq!(usage.process.refused_calls, 0);
    assert_eq!(
        usage.bootstrap_reserved.get() + BACKING_BYTES + std::mem::size_of::<ProgramAllocator>(),
        PROGRAM_BYTES
    );
    Ok(())
}
