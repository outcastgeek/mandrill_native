//! Owned-run driver and observer helpers for scope and fiber lifecycle tests.
use std::sync::Arc;

/// Driver and observer handle pair returned for an owned test run.
pub type OwnedRunHandles<A, E> = (fx::RunDriver<A, E>, fx::RunObserver<A, E>);

/// Create owned run handles using the supplied execution frames.
///
/// # Errors
/// Returns [`fx::memory::MemoryError`] if execution frames cannot be cloned or owned-run admission fails.
pub fn owned<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static>(
    frames: &fx::memory::RunFrames,
    program: &fx::Effect<A, E, R>,
    environment: Arc<R>,
) -> Result<OwnedRunHandles<A, E>, fx::memory::MemoryError> {
    program.try_owned_run_with_frames(environment, frames.try_clone()?, |error| {
        std::panic::resume_unwind(Box::new(format!(
            "scope fixture exhausted owned-run storage: {error:?}"
        )))
    })
}

/// Create cancellable owned run handles using the supplied execution frames.
///
/// # Errors
/// Returns [`fx::memory::MemoryError`] if execution frames cannot be cloned or owned-run admission fails.
pub fn owned_cancellable<
    A: Send + 'static,
    E: Send + 'static,
    R: fx::HasCancellation + Send + Sync + 'static,
>(
    frames: &fx::memory::RunFrames,
    program: &fx::Effect<A, E, R>,
    environment: Arc<R>,
) -> Result<OwnedRunHandles<A, E>, fx::memory::MemoryError> {
    program.try_owned_run_cancellable_with_frames(environment, frames.try_clone()?, |error| {
        std::panic::resume_unwind(Box::new(format!(
            "scope fixture exhausted owned-run storage: {error:?}"
        )))
    })
}
