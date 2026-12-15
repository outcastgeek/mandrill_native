//! Native behavior contracts ported from contentmgmt2; see `CORE_COVERAGE.md`.
use effect::{Effect, Exit};
use std::sync::Arc;
/// Runs an effect with the unit environment and returns its expected success or failure.
///
/// # Errors
/// Returns a diagnostic if the effect exited via defect, interruption, or finalization failure.
#[allow(clippy::needless_pass_by_value)]
fn run<A: Send + 'static, E: Send + std::fmt::Debug + 'static>(
    program: Effect<A, E, ()>,
) -> Result<Result<A, E>, String> {
    match futures_executor::block_on(program.run(Arc::new(()))) {
        Exit::Success(value) => Ok(Ok(value)),
        Exit::Fail(error) => Ok(Err(error)),
        Exit::Die(defect) => Err(format!("unexpected effect exit: defect: {defect:?}")),
        Exit::Interrupted => Err("unexpected effect exit: interrupted".into()),
        Exit::FinalizationFailed(failure) => Err(format!(
            "unexpected effect exit: finalization failed: {failure:?}"
        )),
    }
}

/// Runs an effect with the unit environment and extracts its successful value.
///
/// # Errors
/// Returns a diagnostic describing any failure, defect, interruption, or finalization failure.
fn run_ok<A: Send + 'static, E: Send + std::fmt::Debug + 'static>(
    program: Effect<A, E, ()>,
) -> Result<A, String> {
    run(program)?.map_err(|error| format!("unexpected effect failure: {error:?}"))
}
#[path = "core_contracts/content.rs"]
mod content;
#[path = "core_contracts/definitions_temporal.rs"]
mod definitions_temporal;
#[path = "core_contracts/relations.rs"]
mod relations;
#[path = "core_contracts/workflows.rs"]
mod workflows;
