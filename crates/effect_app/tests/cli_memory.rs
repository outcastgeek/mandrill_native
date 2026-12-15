//! Actual normal CLI linkage and data-policy behavior under a caller total.
use std::path::{Path, PathBuf};
use std::process::{Command, Output};
use std::sync::atomic::{AtomicUsize, Ordering};

/// Atomic sequence making temporary fixture directory names distinct.
static NEXT: AtomicUsize = AtomicUsize::new(0);
/// Finite whole-program allocation budget selected by the integration fixture.
const PROGRAM_TOTAL: &str = "33554432";
/// Valid sample JSON used by the command-line integration fixture.
const INPUT: &[u8] = br#"{"samples":[10,20,-24]}"#;
/// Temporary directory owner removed when the integration scenario ends.
struct Directory(
    #[doc = "Temporary fixture path removed when its directory owner is dropped."] PathBuf,
);
impl Directory {
    /// Construct the configured local fixture or adapter with its required retained resources.
    fn new() -> std::io::Result<Self> {
        let path = std::env::temp_dir().join(format!(
            "effect-app-cli-{}-{}",
            std::process::id(),
            NEXT.fetch_add(1, Ordering::Relaxed)
        ));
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
/// Create a command targeting the built `effect_app` integration-test executable.
fn binary() -> Command {
    Command::new(env!("CARGO_BIN_EXE_effect-app"))
}
/// Configure the executable with finite provider and memory bounds and paths inside the test directory.
fn configured(directory: &Path) -> Command {
    let mut command = binary();
    command
        .arg("--input")
        .arg(directory.join("input.json"))
        .arg("--output")
        .arg(directory.join("output"))
        .arg("--staging")
        .arg(directory.join("staging"))
        .args([
            "--async-workers",
            "2",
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
        ]);
    command
}
/// Assert command success and include captured stdout and stderr on failure.
fn assert_success(output: &Output) {
    assert!(
        output.status.success(),
        "status={} stdout={} stderr={}",
        output.status,
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&output.stderr)
    );
}

#[test]
/// Verify that normal cli system and both managed data policies complete under one total.
fn normal_cli_system_and_both_managed_data_policies_complete_under_one_total() -> std::io::Result<()>
{
    for policy in ["system", "bounded-allocation", "prepared-reuse"] {
        let directory = Directory::new()?;
        std::fs::write(directory.0.join("input.json"), INPUT)?;
        let mut command = configured(&directory.0);
        command.args([
            "--program-memory-bytes",
            PROGRAM_TOTAL,
            "--memory-mode",
            policy,
        ]);
        if policy != "system" {
            // --memory-bytes remains the child DATA budget, independently of
            // the same caller-selected whole-program total in every policy.
            command.args([
                "--memory-bytes",
                "2097152",
                "--input-bytes",
                "64",
                "--output-bytes",
                "1024",
                "--samples",
                "3",
                "--memory-runs",
                "1",
            ]);
        }
        let output = command.output()?;
        assert_success(&output);
        assert_eq!(std::fs::read(directory.0.join("output"))?, b"6\n");
        assert!(!directory.0.join("staging").exists());
        assert_eq!(
            String::from_utf8_lossy(&output.stdout).trim(),
            format!("sum=6 input_bytes={}", INPUT.len())
        );
        assert!(!String::from_utf8_lossy(&output.stderr).contains("program memory:"));
    }
    Ok(())
}

#[test]
/// Verify that too small whole program total refuses before application side effects.
fn too_small_whole_program_total_refuses_before_application_side_effects() -> std::io::Result<()> {
    let directory = Directory::new()?;
    // No input file exists: the startup-budget error must precede input/provider
    // work, and must not be mistaken for an application input error.
    let output = configured(&directory.0)
        .args(["--program-memory-bytes", "1"])
        .output()?;
    assert!(!output.status.success());
    assert!(
        String::from_utf8_lossy(&output.stderr).contains("BudgetExceeded"),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    assert!(!directory.0.join("output").exists());
    assert!(!directory.0.join("staging").exists());
    Ok(())
}

#[test]
/// Verify that help and missing capabilities preserve clap behavior without providers.
fn help_and_missing_capabilities_preserve_clap_behavior_without_providers() -> std::io::Result<()> {
    let help = binary().arg("--help").output()?;
    assert_success(&help);
    let text = String::from_utf8_lossy(&help.stdout);
    assert!(text.contains("--program-memory-bytes"));
    assert!(text.contains("--memory-bytes"));
    let missing = binary().output()?;
    assert_eq!(missing.status.code(), Some(2));
    assert!(String::from_utf8_lossy(&missing.stderr).contains("--program-memory-bytes"));
    let missing_paths = binary()
        .args(["--program-memory-bytes", PROGRAM_TOTAL])
        .output()?;
    assert_eq!(missing_paths.status.code(), Some(2));
    assert!(String::from_utf8_lossy(&missing_paths.stderr).contains("--input"));
    Ok(())
}

#[test]
/// Verify that system mode still rejects managed data limits.
fn system_mode_still_rejects_managed_data_limits() -> std::io::Result<()> {
    let directory = Directory::new()?;
    let output = configured(&directory.0)
        .args([
            "--program-memory-bytes",
            PROGRAM_TOTAL,
            "--memory-bytes",
            "2097152",
        ])
        .output()?;
    assert!(!output.status.success());
    assert!(String::from_utf8_lossy(&output.stderr).contains("Managed limits require"));
    assert!(!directory.0.join("output").exists());
    Ok(())
}
