use effect::{
    Defect, DiagnosticCapacity, DiagnosticOverflow, Diagnostics, Exit, LibraryDefect, LogLevel,
    Logger,
};
use effect_app::{
    AppConfig, AppError, AppMemoryLimits, AppMemoryMode, Files, InputLoadError, LiveApp,
    ManagedAppError, ManagedLiveApp, ManagedStartupError, application, describe,
    managed_application,
};
use std::{
    num::NonZeroUsize,
    path::PathBuf,
    sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
    },
    time::Duration,
};
#[path = "support/scopes.rs"]
/// Shared prepared scope funding used by the integration-test environment.
mod scope_memory;
/// Prepare scope construction and execution storage for the application test.
fn scopes<E: From<AppError> + Send + 'static>()
-> Result<scope_memory::ScopeMemory<E>, effect::memory::MemoryError> {
    use effect::memory::{Bytes, MemoryPlan, Partition, RegionId};
    let region = RegionId::named("application-scope-contract");
    let bytes = Bytes::new(4 * 1024 * 1024);
    let memory = MemoryPlan::new(
        bytes,
        &[Partition {
            id: region,
            capacity: bytes,
        }],
    )?
    .metadata(region)?
    .alignment(64)?
    .prepare()?;
    let scopes = scope_memory::ScopeMemory::prepare_in(&memory, region)?;
    let _sealed = memory.seal();
    Ok(scopes)
}
/// Atomic sequence making temporary fixture directory names distinct.
static NEXT: AtomicUsize = AtomicUsize::new(0);
/// Temporary directory owner removed when the integration scenario ends.
struct Directory(
    #[doc = "Temporary fixture path removed when its directory owner is dropped."] PathBuf,
);
impl Directory {
    /// Construct the configured local fixture or adapter with its required retained resources.
    fn new() -> Result<Self, String> {
        let path = std::env::temp_dir().join(format!(
            "effect-app-{}-{}",
            std::process::id(),
            NEXT.fetch_add(1, Ordering::SeqCst)
        ));
        std::fs::create_dir(&path).map_err(|error| format!("fixture failed: {error:?}"))?;
        Ok(Self(path))
    }
}
impl Drop for Directory {
    /// Retire this owner’s resources, releasing retained payloads when their last owner leaves.
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}
/// Convert a nonzero fixture capacity into its typed representation.
fn nz(value: usize) -> NonZeroUsize {
    assert!(value > 0, "fixture capacity must be positive");
    NonZeroUsize::MIN.saturating_add(value - 1)
}
/// Build the application’s explicit fixture paths, workers, admission, and telemetry policy.
fn config(directory: &Directory) -> AppConfig {
    AppConfig {
        files: Files {
            input: directory.0.join("input.json"),
            staging: directory.0.join("staging"),
            output: directory.0.join("output"),
        },
        async_workers: nz(2),
        cpu_workers: nz(2),
        blocking_workers: nz(2),
        task_admission: nz(8),
        cpu_admission: nz(4),
        blocking_admission: nz(4),
        telemetry_capacity: nz(8),
        diagnostic_overflow: DiagnosticOverflow::DiscardOldest,
        metadata_capacity: nz(2),
        metadata_ttl: Duration::from_secs(1),
        retries: 2,
        retry_delay: Duration::ZERO,
        log_level: LogLevel::Error,
    }
}
/// Construct the ordinary live application from the temporary-directory fixture configuration.
fn app(directory: &Directory) -> Result<LiveApp, String> {
    LiveApp::new(config(directory)).map_err(|error| format!("fixture failed: {error:?}"))
}
/// Execute the selected application fixture and return its complete terminal outcome.
fn run(
    app: &LiveApp,
    scopes: &scope_memory::ScopeMemory<AppError>,
) -> Result<Exit<effect_app::Report, effect::SharedValue<AppError>>, String> {
    let frames = scopes
        .frames
        .try_clone()
        .map_err(|error| format!("scope frames clone failed: {error:?}"))?;
    app.runtime.block_on(async {
        let outcome = application(&scopes.storage, &scopes.execution)
            .run_cancellable_with_frames(Arc::clone(&app.env), frames)
            .await;
        app.drain()
            .await
            .map_err(|error| format!("application providers drain failed: {error:?}"))?;
        Ok(outcome)
    })
}

#[test]
/// Verify that managed modes refuse oversized input then commit using the same backing.
fn managed_modes_refuse_oversized_input_then_commit_using_the_same_backing()
-> Result<(), Box<dyn std::error::Error>> {
    use effect::memory::Bytes;

    let scopes = scopes::<ManagedAppError>()?;
    let exact = br#"{"samples":[10,20,-24]}"#;
    let limits = AppMemoryLimits {
        total_bytes: Bytes::new(256 * 1024),
        input_bytes: nz(exact.len()),
        output_bytes: nz(512),
        samples: nz(3),
        runs: nz(1),
    };
    for mode in [
        AppMemoryMode::BoundedAllocation,
        AppMemoryMode::PreparedReuse,
    ] {
        let directory = Directory::new()?;
        let selected = ManagedLiveApp::new(config(&directory), mode, limits)
            .map_err(|error| format!("managed startup failed: {error:?}"))?;
        let files = &selected.app.env.files;
        let initial = selected.memory_report();
        assert_eq!(initial.reserved, limits.total_bytes);
        std::fs::write(&files.output, b"previous\n")?;

        for oversized in [
            br#"{ "samples":[10,20,-24]}"#.as_slice(),
            br#"{"samples":[1,1,1,1]}"#,
        ] {
            std::fs::write(&files.input, oversized)?;
            let outcome = selected.app.runtime.block_on(
                managed_application(&scopes.storage, &scopes.execution)
                    .run_cancellable_with_frames(
                        Arc::clone(&selected.env),
                        scopes.frames.try_clone()?,
                    ),
            );
            let Exit::Fail(error) = outcome else {
                return Err("oversized managed input did not fail".into());
            };
            assert!(
                error
                    .with(|error| matches!(
                        error,
                        ManagedAppError::Input(InputLoadError::Memory(_))
                    ))
                    .unwrap_or(false)
            );
            assert_eq!(std::fs::read(&files.output)?, b"previous\n");
            assert!(!files.staging.exists());
        }

        for _ in 0..3 {
            std::fs::write(&files.input, exact)?;
            let outcome = selected.app.runtime.block_on(
                managed_application(&scopes.storage, &scopes.execution)
                    .run_cancellable_with_frames(
                        Arc::clone(&selected.env),
                        scopes.frames.try_clone()?,
                    ),
            );
            assert!(
                matches!(outcome, Exit::Success(report) if report.sum == 6 && report.input_bytes == exact.len() as u64)
            );
            assert_eq!(std::fs::read(&files.output)?, b"6\n");
            assert!(!files.staging.exists());
            assert_eq!(selected.memory_report().committed, initial.committed);
        }
        selected.app.runtime.block_on(selected.app.drain())?;
    }
    Ok(())
}

#[test]
/// Verify that managed startup refuses an arena smaller than its required workspaces.
fn managed_startup_refuses_an_arena_smaller_than_its_required_workspaces() -> Result<(), String> {
    let directory = Directory::new()?;
    let limits = AppMemoryLimits {
        total_bytes: effect::memory::Bytes::new(1),
        input_bytes: nz(64),
        output_bytes: nz(64),
        samples: nz(3),
        runs: nz(1),
    };
    for mode in [
        AppMemoryMode::BoundedAllocation,
        AppMemoryMode::PreparedReuse,
    ] {
        assert!(matches!(
            ManagedLiveApp::new(config(&directory), mode, limits),
            Err(ManagedStartupError::Memory(
                effect::memory::MemoryError::BudgetExceeded { .. }
            ))
        ));
    }
    assert!(!config(&directory).files.output.exists());
    Ok(())
}
#[test]
#[allow(clippy::too_many_lines)]
/// Verify that actual file application commits result and telemetry failure preserves success.
fn actual_file_application_commits_result_and_telemetry_failure_preserves_success()
-> Result<(), String> {
    let scopes = scopes::<AppError>().map_err(|error| error.to_string())?;
    let directory = Directory::new()?;
    let mut app = app(&directory)?;
    let current: effect::Effect<effect::TraceContext, AppError, effect_app::AppEnv> =
        effect::span! { name: "fixture-span", effect: effect::Effect::trace_context(), };
    for expected in ["0", "1"] {
        let frames = scopes
            .frames
            .try_clone()
            .map_err(|error| error.to_string())?;
        let outcome = app
            .runtime
            .block_on(current.run_with_frames(Arc::clone(&app.env), frames));
        assert!(
            matches!(outcome, Exit::Success(trace) if trace.span.as_ref().map(effect::SpanId::as_str) == Some(expected))
        );
    }
    std::fs::write(&app.env.files.input, r#"{"samples":[1,2,3]}"#)
        .map_err(|error| format!("fixture failed: {error:?}"))?;
    let diagnostics = Diagnostics::new(
        DiagnosticCapacity::Unbounded,
        DiagnosticOverflow::DiscardOldest,
    );
    Arc::get_mut(&mut app.env)
        .ok_or("unique environment")?
        .logger = Logger::new(
        LogLevel::Debug,
        diagnostics.clone(),
        |annotations| Ok(annotations.clone()),
        |_| Err(Defect::from(LibraryDefect::ProviderClosed)),
    );
    Arc::get_mut(&mut app.env)
        .ok_or("unique environment")?
        .tracer = effect::Tracer::new(
        diagnostics.clone(),
        |annotations| Ok(annotations.clone()),
        |event| Ok(Some(effect::SpanId::new(Arc::clone(&event.name)))),
        |_| Err(Defect::from(LibraryDefect::ProviderClosed)),
    );
    let outcome = run(&app, &scopes)?;
    assert!(matches!(outcome,Exit::Success(report) if report.sum==6));
    assert_eq!(
        std::fs::read_to_string(&app.env.files.output)
            .map_err(|error| format!("fixture failed: {error:?}"))?,
        "6\n"
    );
    assert!(!app.env.files.staging.exists());
    // Exercise the logger failure boundary directly because the application does
    // not need to manufacture log events in its file-processing path.
    let logged: effect::Effect<(), effect::SharedValue<AppError>, effect_app::AppEnv> =
        effect::Effect::log(LogLevel::Error, "fixture event");
    assert!(matches!(
        app.runtime.block_on(logged.run(Arc::clone(&app.env))),
        Exit::Success(())
    ));
    assert_eq!(diagnostics.drain().len(), 2);

    let annotated = effect::span! {
        storage: &scopes.storage,
        annotations: effect::Annotations::from([(Arc::from("source"), Arc::from("fixture"))]),
        effect: effect::span! {
            storage: &scopes.storage,
            name: "funded-fixture-span",
            annotations: effect::Annotations::from([
                (Arc::from("source"), Arc::from("overlay")),
                (Arc::from("operation"), Arc::from("read")),
            ]),
            effect: effect::Effect::trace_context(),
        },
    };
    let outcome = app.runtime.block_on(annotated.run(Arc::clone(&app.env)));
    assert!(
        matches!(outcome, Exit::Fail(error) if error.with(|error| matches!(
        error,
        AppError::Memory(effect::memory::MemoryError::MissingRuntimeStorage)
    )).unwrap_or(false))
    );
    assert_eq!(diagnostics.drain().len(), 0);
    let frames = scopes
        .frames
        .try_clone()
        .map_err(|error| error.to_string())?;
    let outcome = app
        .runtime
        .block_on(annotated.run_with_frames(Arc::clone(&app.env), frames));
    let Exit::Success(trace) = outcome else {
        return Err("funded span and annotations did not complete".into());
    };
    assert_eq!(
        trace.span.as_ref().map(effect::SpanId::as_str),
        Some("funded-fixture-span")
    );
    assert!(matches!(
        &trace.annotations,
        effect::SharedAnnotations::Regional(_)
    ));
    assert_eq!(
        trace.annotations.get("source").map(AsRef::as_ref),
        Some("overlay")
    );
    assert_eq!(
        trace.annotations.get("operation").map(AsRef::as_ref),
        Some("read")
    );
    assert_eq!(diagnostics.drain().len(), 1);

    let failure_directory = Directory::new()?;
    let failure_app = self::app(&failure_directory)?;
    let files = &failure_app.env.files;
    std::fs::write(&files.input, r#"{"samples":[1,2,3]}"#).map_err(|error| error.to_string())?;
    std::fs::create_dir(&files.output).map_err(|error| error.to_string())?;
    assert!(
        matches!(run(&failure_app, &scopes)?, Exit::Fail(error) if error
        .with(|error| matches!(error, AppError::Io(_)))
        .unwrap_or(false))
    );
    assert!(files.output.is_dir());
    assert!(!files.staging.exists());
    Ok(())
}
#[test]
/// Verify that malformed domain input exhausted io and precancellation start no commit.
fn malformed_domain_input_exhausted_io_and_precancellation_start_no_commit() -> Result<(), String> {
    let scopes = scopes::<AppError>().map_err(|error| error.to_string())?;
    let start = |directory: &Directory| {
        let cancellation = scopes
            .frames
            .reserve_cancellation()
            .map_err(|error| error.to_string())?;
        LiveApp::new_with_cancellation(config(directory), cancellation)
            .map_err(|error| format!("fixture failed: {error:?}"))
    };
    let inputs: [Option<&[u8]>; 5] = [
        Some(b"{"),
        Some(br#"{"samples":["invalid"]}"#),
        Some(br#"{"samples":[]}"#),
        Some(&[0xff]),
        None,
    ];
    for (case, text) in inputs.into_iter().enumerate() {
        let directory = Directory::new()?;
        let app = start(&directory)?;
        if let Some(text) = text {
            std::fs::write(&app.env.files.input, text)
                .map_err(|error| format!("fixture failed: {error:?}"))?;
        }
        let outcome = run(&app, &scopes)?;
        match outcome {
            Exit::Fail(error) => assert!(
                error
                    .with(|error| match (case, error) {
                        (0, AppError::JsonSyntax(_))
                        | (1, AppError::Document(_))
                        | (2, AppError::EmptySamples)
                        | (3, AppError::Resource(_)) => true,
                        (4, AppError::Io(error)) => error.kind() == std::io::ErrorKind::NotFound,
                        _ => false,
                    })
                    .unwrap_or(false),
                "unexpected error for {text:?}"
            ),
            Exit::Die(defect) => return Err(format!("input {text:?} defected: {defect:?}")),
            Exit::FinalizationFailed(_) => {
                return Err(format!("input {text:?} failed finalization"));
            }
            Exit::Interrupted => return Err(format!("input {text:?} was interrupted")),
            Exit::Success(_) => return Err(format!("input {text:?} unexpectedly succeeded")),
        }
        assert!(!app.env.files.output.exists());
        assert!(!app.env.files.staging.exists());
    }
    let directory = Directory::new()?;
    let app = start(&directory)?;
    assert!(app.env.cancellation.request());
    assert!(matches!(run(&app, &scopes)?, Exit::Interrupted));
    assert!(!app.env.files.output.exists());
    Ok(())
}
#[test]
/// Verify that provider child failure is reported and every cleanup detail is rendered.
fn provider_child_failure_is_reported_and_every_cleanup_detail_is_rendered() -> Result<(), String> {
    let scopes = scopes::<AppError>().map_err(|error| error.to_string())?;
    let directory = Directory::new()?;
    let app = app(&directory)?;
    std::fs::write(&app.env.files.input, r#"{"samples":[1]}"#)
        .map_err(|error| format!("fixture failed: {error:?}"))?;
    let drain = app
        .env
        .cpu
        .stop()
        .map_err(|error| format!("provider stop failed: {error:?}"))?;
    app.runtime
        .block_on(drain.wait())
        .map_err(|error| format!("provider drain failed: {error:?}"))?;
    let outcome = run(&app, &scopes)?;
    assert!(
        matches!(outcome,Exit::Die(defect) if defect.kind()==effect::DefectKind::Library(LibraryDefect::ProviderClosed))
    );
    assert!(!app.env.files.staging.exists());
    let outcome = Exit::FinalizationFailed(effect::Finalization {
        primary: effect::PrimaryOutcome::Failed(effect::SharedValue::new(
            AppError::ArithmeticOverflow,
        )),
        first: effect::CleanupFailure::ReleaseDefect(Defect::from(LibraryDefect::ProviderClosed)),
        rest: vec![
            effect::CleanupFailure::ReleaseFailure(effect::SharedValue::new(
                AppError::EmptySamples,
            )),
            effect::CleanupFailure::ReleaseInterrupted,
        ]
        .into(),
    });
    let rendered = describe(outcome);
    assert!(
        rendered.contains("ArithmeticOverflow")
            && rendered.contains("EmptySamples")
            && rendered.contains("Interrupted")
    );
    Ok(())
}
