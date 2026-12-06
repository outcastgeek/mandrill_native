use super::super::{HasRequestScope, PreparedBatchRunner, RequestResolverError};
use super::prepared_batch::{CompletionStorage, PreparedValueBatch, clone_with_diagnostics};
use super::{
    BatchEntries, CapacityMapper, ResolverState, failed, finish_failed_batch, settle_batch,
    share_prepared_request,
};
use crate::fiber::prepared_fork_task_layout;
use crate::internal::runtime::{self, Context, PreparedNestedReservation};
use crate::memory::{Bytes, FramePool, MemoryError, PreparedMemory, RegionId};
use crate::{Defect, Exit, HasTaskSpawner, RequestGroup, SharedValue};
use futures_util::FutureExt;
use std::alloc::Layout;
use std::panic::AssertUnwindSafe;
use std::sync::{Arc, Weak};

/// Preadmitted input, outcome, and evaluation frames for executing one concrete prepared batch.
type Evaluation<Q, A, E> = PreparedNestedReservation<super::PreparedRequestBatch<Q, A, E>, E>;

/// One prepared batch's owned request values and runtime evaluation reservations.
pub(super) struct PreparedInvocation<Q: Send + 'static, A: Send + 'static, E: Send + 'static> {
    /// Prepared request writer, completion identity, and first diagnostic reservation.
    values: PreparedValueBatch<Q, A, E>,
    /// Reserved evaluator backing for this invocation's terminal outcome.
    evaluation: Evaluation<Q, A, E>,
}

impl<Q: Send + 'static, A: Send + 'static, E: Send + 'static> PreparedInvocation<Q, A, E> {
    /// Calculate the frame count and common layout for batch evaluator reservations.
    fn frames(count: usize) -> Result<(usize, Layout), MemoryError> {
        let (output, store) = Evaluation::<Q, A, E>::layouts();
        let layout = Layout::from_size_align(
            output.size().max(store.size()),
            output.align().max(store.align()),
        )
        .map_err(|_| MemoryError::InvalidLayout)?;
        Ok((
            count
                .checked_mul(2)
                .ok_or(MemoryError::ArithmeticOverflow)?,
            layout,
        ))
    }

    /// Calculate the bytes needed for the selected number of simultaneous evaluations.
    pub(super) fn storage_bytes(count: usize) -> Result<Bytes, MemoryError> {
        let (count, layout) = Self::frames(count)?;
        FramePool::storage_bytes(count, layout)
    }

    /// Prepare the frame pool that backs nested batch evaluation.
    pub(super) fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        count: usize,
    ) -> Result<FramePool<'static>, MemoryError> {
        let (count, layout) = Self::frames(count)?;
        memory.frames(region, count, layout)
    }

    /// Attach admitted evaluation frames to an owned prepared batch.
    pub(super) fn reserve(
        pool: &FramePool<'static>,
        values: PreparedValueBatch<Q, A, E>,
    ) -> Result<Self, MemoryError> {
        Ok(Self {
            values,
            evaluation: Evaluation::reserve(pool)?,
        })
    }
}

/// Retain batch entries and remove their registry ownership at retirement.
pub(super) struct BatchTracking<Q, A, E, R>
where
    Q: Send + 'static,
    A: Send + 'static,
    E: Send + 'static,
    R: HasTaskSpawner + HasRequestScope + Send + Sync + 'static,
{
    /// Entries kept live through evaluation and terminal publication.
    pub(super) entries: BatchEntries<A, E>,
    /// Weak registry owner so a pending batch cannot retain the entire resolver.
    pub(super) owner: Weak<ResolverState<Q, A, E, R>>,
}

impl<Q, A, E, R> Drop for BatchTracking<Q, A, E, R>
where
    Q: Send + 'static,
    A: Send + 'static,
    E: Send + 'static,
    R: HasTaskSpawner + HasRequestScope + Send + Sync + 'static,
{
    /// Unregister each tracked entry if its parent resolver still exists.
    fn drop(&mut self) {
        if let Some(owner) = self.owner.upgrade() {
            for entry in self.entries.entries() {
                owner.forget(entry);
            }
        }
    }
}

/// Complete owned launch state for a prepared request batch.
pub(super) struct PreparedBatchTask<Q, A, E, R>
where
    Q: Send + 'static,
    A: Send + 'static,
    E: Send + 'static,
    R: HasTaskSpawner + HasRequestScope + Send + Sync + 'static,
{
    /// Batch grouping presented to the resolver callback.
    pub(super) group: RequestGroup,
    /// Owned batch input and preadmitted evaluator frames.
    pub(super) invocation: PreparedInvocation<Q, A, E>,
    /// Entry retention and registry retirement guard.
    pub(super) tracking: BatchTracking<Q, A, E, R>,
    /// Selected resolver callback that consumes prepared batch input.
    pub(super) run: Arc<PreparedBatchRunner<Q, A, E, R>>,
    /// Mapper for physical capacity refusal while evaluating or publishing the batch.
    pub(super) capacity: Arc<CapacityMapper<E>>,
    /// Environment retained by the parent invocation.
    pub(super) env: Arc<R>,
    /// Runtime context used for protected evaluation and cancellation.
    pub(super) context: Context,
}

impl<Q, A, E, R> PreparedBatchTask<Q, A, E, R>
where
    Q: Send + 'static,
    A: Send + 'static,
    E: Send + 'static,
    R: HasTaskSpawner + HasRequestScope + Send + Sync + 'static,
{
    /// Layout of the prepared fork task that drives this batch to publication.
    pub(super) fn layout() -> Layout {
        prepared_fork_task_layout(Self::run)
    }

    /// Execute the selected batch, verify its output ownership and cardinality, and settle all entries.
    pub(super) async fn run(self) -> Exit<(), RequestResolverError<E>> {
        let Self {
            group,
            invocation,
            tracking,
            run,
            capacity,
            env,
            context,
        } = self;
        if context.cancelled() {
            return Exit::Interrupted;
        }
        let entries = tracking.entries.entries();
        let capacity_failure = |error| finish_failed_batch(entries, Exit::Fail(capacity(error)));
        let work = async {
            let PreparedInvocation { values, evaluation } = invocation;
            let PreparedValueBatch {
                writer,
                expected,
                first_copy,
            } = values;
            let execution_context = match context.try_capture() {
                Ok(context) => context,
                Err(error) => return capacity_failure(error),
            };
            let program = run(group, writer);
            let outcome = runtime::evaluate_context_reserved(&context, evaluation, |finish| {
                program.execute(env, execution_context, finish)
            })
            .await;
            match outcome.into_failure() {
                Ok(outcomes) => {
                    if !expected.accepts(&outcomes) {
                        return capacity_failure(MemoryError::InvalidRange);
                    }
                    let count = match outcomes.written() {
                        Ok(count) => count,
                        Err(error) => return capacity_failure(error),
                    };
                    if count != entries.len() {
                        return settle_batch(entries, count, std::iter::empty());
                    }
                    if !outcomes.verify_outcomes() {
                        return capacity_failure(MemoryError::MissingRuntimeStorage);
                    }
                    for (offset, entry) in entries.iter().enumerate() {
                        let (Some(result), Some(completion)) = (
                            outcomes.take_outcome(offset),
                            expected.take_completion(offset),
                        ) else {
                            return capacity_failure(MemoryError::MissingRuntimeStorage);
                        };
                        entry.complete(share_prepared_request(result, completion));
                    }
                    Exit::Success(())
                }
                Err(failure) => {
                    if !expected.verify_completions() {
                        return capacity_failure(MemoryError::MissingRuntimeStorage);
                    }
                    let Some(completion) = expected.take_completion(0) else {
                        return capacity_failure(MemoryError::MissingRuntimeStorage);
                    };
                    let (failure, value) =
                        completion.share::<()>(failure, RequestResolverError::BatchFailed);
                    drop(value);
                    let mut first_copy = Some(first_copy);
                    for (offset, entry) in entries.iter().enumerate() {
                        let mut copy = if offset == 0 {
                            first_copy.take()
                        } else {
                            expected
                                .take_completion(offset)
                                .map(CompletionStorage::into_diagnostics)
                        };
                        let observed = clone_with_diagnostics(&failure, &mut copy);
                        entry.complete(failed::<_, SharedValue<A>, _>(observed));
                    }
                    failure
                }
            }
        };
        let outcome = AssertUnwindSafe(work)
            .catch_unwind()
            .await
            .unwrap_or_else(|panic| {
                let defect = Defect::from_panic(panic);
                finish_failed_batch(entries, Exit::Die(defect))
            });
        drop(tracking);
        outcome
    }
}
