//! Counted prepared scope ownership over the existing Scope phase/close engine.
//! Finalizer batches and suffix destinations are provisioned before body entry.
use super::storage::SegmentLease;
use super::{
    FinalizerBatch, Inner, Phase, Registered, RegistrationError, Scope, ScopeCloseStatus, ScopeLink,
};
use crate::internal::runtime::{self, Context, Finish, Step};
use crate::internal::runtime_storage::Consume;
use crate::memory::{
    Bytes, FixedVector, FramePool, MemoryError, PreparedMemory, RegionId, SharedSlot, SlotPool,
};
use crate::{Defect, Effect, Exit, LibraryDefect, Release};
use std::alloc::Layout;
use std::marker::PhantomData;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::sync::{Arc, Mutex};

/// Pre-reserved close observers linked under the canonical scope phase gate.
pub(super) mod closed;
pub use closed::PreparedCloseWait;
/// Affine checkpoint release using pre-admitted dispatch and resume controls.
mod checkpoint;
/// Prepared transition adapter for the common canonical close engine.
mod drain;
pub use checkpoint::ReservedCheckpoint;
pub use drain::{PreparedScopeClose, PreparedScopeCloseDemand};
/// Reusable scope rows whose generations remain retained through all observers and detached batches.
mod pool;
/// Acquisition promises and resource ownership installed before cancellation or publication.
mod resource;
pub use resource::AdmittedScopedAcquisition;
pub use resource::{
    acquire_with_ordinary_scope, admit_with_ordinary_scope, admit_with_prepared_scope,
    ordinary_releaser, run_ordinary,
};
/// Shared body-to-close ownership handoff for dedicated and pooled scopes.
mod start;
pub use pool::PreparedScopePool;
pub use resource::{
    PreparedCleanupDemand, PreparedFutureResourceBinding, PreparedFutureResourcePlan,
    PreparedResourceBinding, PreparedResourceDemand, PreparedResourcePlan, PreparedResourceValue,
};

/// A root batch plus this many simultaneous detached suffix batches. Each batch
/// has its own fixed capacity; all storage is provisioned, not grown on transfer.
#[derive(Clone, Copy, Debug)]
pub struct PreparedScopeLimits {
    /// Fixed registration capacity of each root or detached batch.
    pub finalizers: usize,
    /// Maximum simultaneous detached suffix batches allowed for each admitted scope.
    pub segments: usize,
}
#[derive(Clone, Copy, Debug)]
/// Concrete aggregate scope storage and retention demand calculated before business execution.
pub struct PreparedScopeDemand {
    /// Exact requested collection/control payloads, before region allocation
    /// headers/padding. Region reports include the complete backing charges.
    pub storage_payload: Bytes,
    /// Number of region allocation requests required by the concrete demand.
    pub allocation_requests: usize,
    /// Aggregate registration allowance across all root and detached batches.
    pub maximum_retained_finalizers: usize,
    /// Two buffers per concurrently executing scoped owner; direct close, release,
    /// and resource admissions reserve their own additional buffers.
    pub cleanup_accumulators: usize,
    /// Checkout and body-construction catch sites per concurrent scoped pool run.
    pub panic_sites: usize,
}
impl PreparedScopeLimits {
    /// Concrete typed layout demand for generated configuration/preparation code.
    /// Callback frame/factory demand remains separately selected and checked.
    ///
    /// # Errors
    ///
    /// Returns arithmetic overflow or invalid layout for unrepresentable limits.
    pub fn demand<E: Send + 'static>(self) -> Result<PreparedScopeDemand, MemoryError> {
        self.pool_demand::<E>(1)
    }
    ///
    /// # Errors
    ///
    /// Returns arithmetic overflow or invalid layout for unrepresentable limits
    /// or scope counts.
    pub fn pool_demand<E: Send + 'static>(
        self,
        scopes: usize,
    ) -> Result<PreparedScopeDemand, MemoryError> {
        let batches = self
            .segments
            .checked_add(1)
            .and_then(|count| count.checked_mul(scopes))
            .ok_or(MemoryError::ArithmeticOverflow)?;
        let values = Layout::array::<crate::scope::Registration<E>>(self.finalizers)
            .map_err(|_| MemoryError::InvalidLayout)?;
        let storage_payload = Bytes::new(values.size())
            .checked_mul(batches)?
            .checked_add(SlotPool::<
                FixedVector<'static, crate::scope::Registration<E>>,
            >::storage_bytes(batches)?)?
            .checked_add(SlotPool::<Inner<E>>::storage_bytes(scopes)?)?;
        Ok(PreparedScopeDemand {
            storage_payload,
            allocation_requests: if self.finalizers == 0 {
                2
            } else {
                batches
                    .checked_add(2)
                    .ok_or(MemoryError::ArithmeticOverflow)?
            },
            panic_sites: scopes
                .checked_mul(2)
                .ok_or(MemoryError::ArithmeticOverflow)?,
            cleanup_accumulators: scopes
                .checked_mul(2)
                .ok_or(MemoryError::ArithmeticOverflow)?,
            maximum_retained_finalizers: self
                .finalizers
                .checked_mul(batches)
                .ok_or(MemoryError::ArithmeticOverflow)?,
        })
    }
}

/// Shareable handle, not execution ownership. Dropping a handle does not extend
/// or close the scope; the dedicated owner retains canonical cleanup authority.
pub struct PreparedScope<E: Send + 'static> {
    /// Retained scope state preserving this generation through settlement and batch return.
    pub(super) inner: SharedSlot<'static, Inner<E>>,
    /// Provisioned fixed-capacity batches used for root and detached suffix storage.
    batches: SlotPool<'static, FixedVector<'static, crate::scope::Registration<E>>>,
    /// Prepared callback frame pool selected for finalizer dispatch.
    callbacks: FramePool<'static>,
    /// Pre-admitted cleanup configuration or accumulator retained for this operation.
    cleanup: Option<crate::PreparedCleanupConfig<E>>,
    /// Optional prepared pool used to reserve raw panic diagnostics before callbacks run.
    panic_pool: Option<crate::PreparedPanicPool>,
}
pub use resource::entry::Entry as PreparedScopeEntry;
impl<E: Send + 'static> PreparedScope<E> {
    /// Transfer only an unclaimed settled cleanup outcome. Close observers do
    /// not use this; an affine child's replacement owner uses it after the
    /// original canonical close consumer has ended or been abandoned.
    pub(crate) fn take_unclaimed_closed_outcome(
        &self,
    ) -> Result<Option<Exit<(), E>>, crate::LibraryDefect> {
        let mut state = self.inner.state.lock();
        if state.phase != Phase::Closed {
            return Err(crate::LibraryDefect::MissingInterpreterOutcome);
        }
        Ok(state.outcome.take())
    }
    /// Borrows the selected cleanup configuration, refusing an unsupported or absent cleanup contract.
    pub(crate) fn cleanup_config(&self) -> Result<&crate::PreparedCleanupConfig<E>, MemoryError> {
        self.cleanup
            .as_ref()
            .ok_or(MemoryError::UnsupportedRunContract)
    }

    /// Checks out an optional diagnostic reservation from the explicitly selected panic pool.
    pub(crate) fn reserve_panic(
        &self,
    ) -> Result<Option<crate::PreparedPanicReservation>, MemoryError> {
        self.panic_pool
            .as_ref()
            .map(crate::PreparedPanicPool::try_reserve)
            .transpose()
    }
    /// Reserves one independent cleanup-failure accumulator before dispatch can run user cleanup.
    pub(crate) fn reserve_cleanup_buffer(&self) -> Result<crate::CleanupFailures<E>, MemoryError> {
        let cleanup = self
            .cleanup
            .as_ref()
            .ok_or(MemoryError::UnsupportedRunContract)?;
        cleanup.pool.reserve(&cleanup.frames)
    }

    /// Promises a physical root-finalizer vacancy before resource acquisition; closed scope becomes `MemoryError::Closed`.
    pub(crate) fn reserve_entry_preflight(&self) -> Result<PreparedScopeEntry<E>, MemoryError> {
        PreparedScopeEntry::reserve(self).map_err(|error| match error {
            resource::entry::PreflightError::Capacity(error) => error,
            resource::entry::PreflightError::Closed => MemoryError::Closed,
        })
    }

    ///
    /// # Errors
    ///
    /// Returns a memory refusal if any retained ownership handle cannot be copied.
    /// The original owner and its stored state remain unchanged.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            inner: self.inner.try_clone()?,
            batches: self.batches.try_clone()?,
            callbacks: self.callbacks.try_clone()?,
            panic_pool: self
                .panic_pool
                .as_ref()
                .map(crate::PreparedPanicPool::try_clone)
                .transpose()?,
            cleanup: self
                .cleanup
                .as_ref()
                .map(crate::PreparedCleanupConfig::try_clone)
                .transpose()?,
        })
    }
    /// Acquire the suffix destination and retained scope handle BEFORE executing
    /// a nested body/acquisition. Release uses this exact physical destination.
    ///
    /// # Errors
    ///
    /// Returns a memory refusal if scope retention or segment checkout fails,
    /// if the scope is closed, or if its checkpoint representation is unavailable.
    pub fn checkpoint(&self) -> Result<PreparedCheckpoint<E>, MemoryError> {
        let inner = self.inner.try_clone()?;
        let mut state = self.inner.state.lock();
        if state.phase != Phase::Open {
            return Err(MemoryError::Closed);
        }
        if state.segments_in_use >= state.segment_limit.unwrap_or(0) {
            return Err(MemoryError::NoSlot);
        }
        let batch = FinalizerBatch::prepared(self.batches.checkout()?);
        state.segments_in_use += 1;
        Ok(PreparedCheckpoint {
            scope: SegmentLease { inner },
            batch,
            index: state
                .finalizers
                .checkpoint_sequence()
                .ok_or(MemoryError::UnsupportedRunContract)?,
        })
    }
    /// Generated admission registers only empty/unacquired guarded records here.
    /// Refusal is outside business E and before acquisition/factory invocation.
    pub(crate) fn register_preflight(&self, finalizer: Registered<E>) -> Result<(), MemoryError> {
        Scope::<E>::register_inner(&self.inner, finalizer).map_err(|error| match error {
            RegistrationError::Full(finalizer) => {
                drop(finalizer);
                MemoryError::NoSlot
            }
            RegistrationError::Closed(finalizer) => {
                drop(finalizer);
                MemoryError::Closed
            }
        })
    }
    /// Awaits canonical closed status without claiming the owner's retained cleanup outcome.
    pub async fn closed(&self) -> ScopeCloseStatus {
        Scope::<E>::closed_inner(&self.inner).await
    }
    /// Admit one close before returning its single-use Effect. A diagnostic
    /// refusal is returned directly and never invokes the capacity mapper.
    ///
    /// # Errors
    ///
    /// Returns missing or refused panic storage or scope ownership refusal
    /// before constructing the lazy close operation. Later execution refusals
    /// use the supplied capacity mapper.
    pub fn admit_close<R, M>(
        &self,
        on_capacity: M,
    ) -> Result<Effect<ScopeCloseStatus, E, R>, MemoryError>
    where
        R: Send + Sync + 'static,
        M: Fn(MemoryError) -> E + Send + Sync + 'static,
    {
        let panic = self
            .reserve_panic()?
            .ok_or(MemoryError::UnsupportedRunContract)?;
        let scope = self.try_clone()?;
        let candidate = Mutex::new(Some((scope, panic)));
        Ok(Effect::new(move |_, context, finish| {
            let candidate = candidate
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .take();
            let Some((scope, panic)) = candidate else {
                return runtime::finish(
                    finish,
                    Exit::Die(Defect::from(LibraryDefect::ScopeOutcomeConsumed)),
                );
            };
            let buffer = match scope.reserve_cleanup_buffer() {
                Ok(buffer) => buffer,
                Err(error) => {
                    return runtime::finish(
                        finish,
                        capacity_outcome_prepared(error, &on_capacity, panic),
                    );
                }
            };
            let inner = match scope.inner.try_clone() {
                Ok(inner) => inner,
                Err(error) => {
                    return runtime::finish(
                        finish,
                        capacity_outcome_prepared(error, &on_capacity, panic),
                    );
                }
            };
            let observed = match scope.inner.try_clone() {
                Ok(inner) => ScopeLink::Prepared(inner),
                Err(error) => {
                    return runtime::finish(
                        finish,
                        capacity_outcome_prepared(error, &on_capacity, panic),
                    );
                }
            };
            let Some(frames) = context.frames() else {
                return runtime::finish(
                    finish,
                    capacity_outcome_prepared(
                        MemoryError::MissingRuntimeStorage,
                        &on_capacity,
                        panic,
                    ),
                );
            };
            let acknowledgement = match frames.reserve() {
                Ok(frame) => frame,
                Err(error) => {
                    return runtime::finish(
                        finish,
                        capacity_outcome_prepared(error, &on_capacity, panic),
                    );
                }
            };
            ScopeLink::Prepared(inner).join_close_prepared(
                Exit::Success(()),
                crate::internal::runtime_storage::Once::prepared(
                    acknowledgement,
                    CloseAcknowledgement { observed, finish },
                ),
                buffer,
                |scope, primary, finish| {
                    scope.join_existing_prepared(primary, finish, frames, |error| {
                        capacity_outcome_prepared(error, &on_capacity, panic)
                    })
                },
            )
        }))
    }
    /// Concurrent/late close follows the same join/acknowledgment engine. Capacity
    /// for extra sharing is mapped explicitly; the dedicated owner's canonical
    /// close handles were already acquired before its body was invoked.
    pub fn close<R, M>(self, on_capacity: M) -> Effect<ScopeCloseStatus, E, R>
    where
        R: Send + Sync + 'static,
        M: Fn(MemoryError) -> E + Send + Sync + 'static,
    {
        Effect::new(move |_, context, finish| {
            let buffer = match self.reserve_cleanup_buffer() {
                Ok(buffer) => buffer,
                Err(error) => return failed(finish, error, &on_capacity),
            };
            let scope = match self.inner.try_clone() {
                Ok(scope) => scope,
                Err(error) => return failed(finish, error, &on_capacity),
            };
            let observed = match self.inner.try_clone() {
                Ok(scope) => ScopeLink::Prepared(scope),
                Err(error) => return failed(finish, error, &on_capacity),
            };
            let Some(frames) = context.frames() else {
                return failed(finish, MemoryError::MissingRuntimeStorage, &on_capacity);
            };
            let acknowledgement = match frames.reserve() {
                Ok(frame) => frame,
                Err(error) => return failed(finish, error, &on_capacity),
            };
            ScopeLink::Prepared(scope).join_close_prepared(
                Exit::Success(()),
                crate::internal::runtime_storage::Once::prepared(
                    acknowledgement,
                    CloseAcknowledgement { observed, finish },
                ),
                buffer,
                |scope, primary, finish| {
                    scope.join_existing_prepared(primary, finish, frames, |error| {
                        catch_unwind(AssertUnwindSafe(|| Exit::Fail(on_capacity(error))))
                            .unwrap_or_else(|panic| Exit::Die(Defect::from_panic(panic)))
                    })
                },
            )
        })
    }
}

/// Close-status observation paired with the continuation awaiting acknowledgment.
struct CloseAcknowledgement<E: Send + 'static> {
    /// Retained canonical scope link used to inspect status or take the settled owned outcome.
    observed: ScopeLink<E>,
    /// One-shot continuation invoked after this operation's settlement work completes.
    finish: crate::internal::runtime::Finish<ScopeCloseStatus, E>,
}
impl<E: Send + 'static>
    crate::internal::runtime_storage::Consume<Exit<(), E>, crate::internal::runtime::Step>
    for CloseAcknowledgement<E>
{
    /// Consumes this one-shot transition and transfers its admitted captures into the next cleanup or terminal step.
    fn consume(self, outcome: Exit<(), E>) -> crate::internal::runtime::Step {
        let outcome = match outcome.into_failure() {
            Ok(()) => Exit::Success(self.observed.status()),
            Err(failure) => failure,
        };
        self.finish
            .call(outcome)
            .unwrap_or(crate::internal::runtime::Step::Done)
    }
}
/// Owned close-status observation retaining its awaiting continuation.
struct CloseOwnedAcknowledgement<E: Send + 'static> {
    /// Retained canonical scope link used to inspect status or take the settled owned outcome.
    observed: ScopeLink<E>,
    /// One-shot continuation invoked after this operation's settlement work completes.
    finish: crate::internal::runtime::Finish<(), E>,
}
impl<E: Send + 'static>
    crate::internal::runtime_storage::Consume<Exit<(), E>, crate::internal::runtime::Step>
    for CloseOwnedAcknowledgement<E>
{
    /// Consumes this one-shot transition and transfers its admitted captures into the next cleanup or terminal step.
    fn consume(self, outcome: Exit<(), E>) -> crate::internal::runtime::Step {
        let outcome = match outcome.into_failure::<()>() {
            Ok(()) => Scope::<E>::take_outcome_inner(self.observed.inner(), true),
            Err(failure) => failure,
        };
        self.finish
            .call(outcome)
            .unwrap_or(crate::internal::runtime::Step::Done)
    }
}
impl<E: Send + 'static> PreparedScope<E> {
    /// Reserves and runs canonical close with caller-funded controls, returning observed close status without taking the cleanup outcome.
    pub(crate) fn close_with_storage<R: Send + Sync + 'static>(
        &self,
        storage: &crate::EffectConstruction<R, E>,
    ) -> Effect<ScopeCloseStatus, E, R> {
        self.close_with_control(storage, |observed, finish| CloseAcknowledgement {
            observed,
            finish,
        })
        .with_cleanup_bound(Some(0))
    }
    /// Reserves and runs canonical close with caller-funded controls, then transfers its retained cleanup outcome to the owning continuation.
    pub(crate) fn close_owned_with_storage<R: Send + Sync + 'static>(
        &self,
        storage: &crate::EffectConstruction<R, E>,
    ) -> Effect<(), E, R> {
        self.close_with_control(storage, |observed, finish| CloseOwnedAcknowledgement {
            observed,
            finish,
        })
        .with_cleanup_bound(
            self.cleanup
                .as_ref()
                .map(crate::PreparedCleanupConfig::retained_entries),
        )
    }
    /// Both public ownership contracts use the existing canonical drain, with
    /// their concrete terminal control admitted before close begins.
    fn close_with_control<A, R, C>(
        &self,
        storage: &crate::EffectConstruction<R, E>,
        control: fn(ScopeLink<E>, crate::internal::runtime::Finish<A, E>) -> C,
    ) -> Effect<A, E, R>
    where
        A: Send + 'static,
        R: Send + Sync + 'static,
        C: crate::internal::runtime_storage::Consume<Exit<(), E>, crate::internal::runtime::Step>
            + Send
            + 'static,
    {
        let scope = match self.try_clone() {
            Ok(scope) => scope,
            Err(error) => return Effect::construction_refused(storage, error),
        };
        let mapper = storage.on_capacity;
        Effect::new_in(storage, move |_, context, finish| {
            let prepare = (|| {
                let pool = context.frames().ok_or(MemoryError::MissingRuntimeStorage)?;
                let protected = context.try_protected()?;
                let after = pool.reserve::<C>()?;
                let observed = ScopeLink::Prepared(scope.inner.try_clone()?);
                let close = scope.reserve_acknowledgement(pool, &protected)?;
                Ok::<_, MemoryError>((after, observed, close))
            })();
            match prepare {
                Ok((after, observed, close)) => {
                    close
                        .dispatch(
                            Exit::Success(()),
                            crate::internal::runtime::prepared_graph::Continuation(
                                crate::internal::runtime_storage::Once::prepared(
                                    after,
                                    control(observed, finish),
                                ),
                            ),
                        )
                        .0
                }
                Err(error) => finish
                    .call(runtime::capacity_failure(mapper, error))
                    .unwrap_or(crate::internal::runtime::Step::Done),
            }
        })
    }
}

/// Pre-execution scope admission failure, preserving caught checkout defects.
#[derive(Debug)]
pub enum PreparedScopeAdmissionError {
    /// Physical storage or retained-owner admission refused before the protected business operation.
    Memory(/** Owned payload whose lifetime is retained by this variant or adapter. */ MemoryError),
    /// Scope lifecycle admission failed through the existing defect channel.
    Defect(/** Owned payload whose lifetime is retained by this variant or adapter. */ Defect),
}

/// Dedicated owner of one prepared scope, including never-started/abandoned body
/// cleanup. This is one scope handoff, not a reusable opaque `PreparedRun` recipe.
pub struct PreparedScopeOwner<E: Send + 'static> {
    /// Retained identity of the scope whose lifecycle governs this operation.
    scope: PreparedScope<E>,
    /// Whether canonical cleanup has completed, suppressing owner-loss invalidation on drop.
    settled: bool,
}
impl<E: Send + 'static> Drop for PreparedScopeOwner<E> {
    /// Retires this affine owner, withdrawing observation or invalidating abandoned state before its backing is released.
    fn drop(&mut self) {
        if !self.settled {
            Scope::<E>::abandon_inner(&self.scope.inner);
        }
    }
}
impl<E: Send + 'static> PreparedScopeOwner<E> {
    /// Reserves one independent cleanup-failure accumulator before dispatch can run user cleanup.
    pub(crate) fn reserve_cleanup_buffer(&self) -> Result<crate::CleanupFailures<E>, MemoryError> {
        let cleanup = self
            .scope
            .cleanup
            .as_ref()
            .ok_or(MemoryError::UnsupportedRunContract)?;
        cleanup.pool.reserve(&cleanup.frames)
    }

    ///
    /// # Errors
    ///
    /// Propagates selected-region scope-pool preparation and initial checkout
    /// failures for the selected limits and callback frames.
    pub fn prepare(
        memory: &PreparedMemory<'static>,
        metadata: RegionId,
        limits: PreparedScopeLimits,
        callbacks: FramePool<'static>,
    ) -> Result<Self, MemoryError> {
        PreparedScopePool::prepare(memory, metadata, 1, limits, callbacks)?.checkout()
    }
    /// Prepare a dedicated scope with explicitly selected cleanup storage.
    ///
    /// # Errors
    ///
    /// Propagates scope-pool preparation, cleanup/frame-contract validation
    /// and initial checkout failures.
    pub fn prepare_with_cleanup(
        memory: &PreparedMemory<'static>,
        metadata: RegionId,
        limits: PreparedScopeLimits,
        callbacks: FramePool<'static>,
        cleanup: crate::PreparedCleanupConfig<E>,
    ) -> Result<Self, MemoryError> {
        PreparedScopePool::prepare(memory, metadata, 1, limits, callbacks)?
            .with_cleanup(cleanup)
            .checkout()
    }
    /// Attach an explicitly prepared pool before starting this dedicated scope.
    ///
    /// # Errors
    ///
    /// Returns `NoSlot` if the supplied panic pool has zero capacity.
    pub fn with_panic_diagnostics(
        mut self,
        pool: crate::PreparedPanicPool,
    ) -> Result<Self, MemoryError> {
        if pool.capacity() < 1 {
            return Err(MemoryError::NoSlot);
        }
        self.scope.panic_pool = Some(pool);
        Ok(self)
    }
    ///
    /// # Errors
    ///
    /// Returns a memory refusal if regional ownership cannot be retained.
    /// The original handle and its recorded value remain unchanged.
    pub fn handle(&self) -> Result<PreparedScope<E>, MemoryError> {
        self.scope.try_clone()
    }
    /// Acquire all owner/close handles before calling the body. Description clones
    /// coordinate this single ownership transfer; a consumed owner is a defect,
    /// as in existing single-use release/ownership adapters, not hidden capacity.
    /// Result covers checked owner sharing, NOT fallible provisioning of the
    /// ordinary Effect description Arc, which remains an explicit legacy domain.
    ///
    /// # Errors
    ///
    /// Returns scope/close ownership, cleanup-buffer, panic or callback-frame
    /// reservation refusal before invoking the body.
    pub fn into_effect<A, R, F>(self, body: F) -> Result<Effect<A, E, R>, MemoryError>
    where
        A: Send + 'static,
        R: Send + Sync + 'static,
        F: FnOnce(PreparedScope<E>) -> Effect<A, E, R> + Send + 'static,
    {
        let panic = self.scope.reserve_panic()?;
        let cleanup_buffer = self.reserve_cleanup_buffer()?;
        let close_buffer = self.reserve_cleanup_buffer()?;
        let handle = self.scope.try_clone()?;
        let closing = ScopeLink::Prepared(self.scope.inner.try_clone()?);
        let frames = start::CloseFrames::reserve(&closing, &self.scope.callbacks)?;
        let candidate = Mutex::new(Some((
            self,
            handle,
            closing,
            body,
            cleanup_buffer,
            close_buffer,
            panic,
            frames,
        )));
        Ok(Effect::new(move |env, context, finish| {
            let candidate = candidate
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .take();
            let Some((owner, handle, closing, body, cleanup_buffer, close_buffer, panic, frames)) =
                candidate
            else {
                return runtime::finish(
                    finish,
                    Exit::Die(Defect::from(LibraryDefect::ScopeOutcomeConsumed)),
                );
            };
            start::start(
                (
                    owner,
                    handle,
                    closing,
                    cleanup_buffer,
                    close_buffer,
                    panic,
                    frames,
                ),
                move |scope| Ok(body(scope)),
                env,
                context,
                finish,
                |error| Exit::Die(error.into()),
            )
        }))
    }
}

/// An owned suffix destination, acquired before a nested body. Its batch remains
/// held through every awaited finalizer; no post-body allocation or `split_off`.
pub struct PreparedCheckpoint<E: Send + 'static> {
    // Unused/drop-only checkpoints also return the physical batch before their
    // quota/inner owner; successful releases transfer that order into the batch.
    /// Pre-acquired destination batch that receives this checkpoint's detached suffix.
    batch: FinalizerBatch<E>,
    /// Retained identity of the scope whose lifecycle governs this operation.
    scope: SegmentLease<E>,
    /// Registration sequence marking the first finalizer included in the checkpoint suffix.
    index: usize,
}
impl<E: Send + 'static> PreparedCheckpoint<E> {
    /// Detaches registrations at or after this checkpoint sequence only while the scope is open, then attaches the retained segment charge to the returned batch.
    pub(crate) fn take_suffix(self) -> Result<FinalizerBatch<E>, FinalizerBatch<E>> {
        let work = {
            let mut state = self.scope.inner.state.lock();
            if state.phase == Phase::Open {
                state.finalizers.reserved_suffix(self.index, self.batch)
            } else {
                Err(self.batch)
            }
        };
        work.map(|mut work| {
            work.retain_scope(self.scope);
            work
        })
    }

    /// Builds a single-use release description that detaches and drains this checkpoint suffix in reverse registration order; closed or consumed checkpoints retain their existing defect channels.
    pub fn release<R: Send + Sync + 'static>(self) -> Effect<(), E, R> {
        let candidate = Mutex::new(Some(self));
        Effect::new(move |env, context, finish| {
            let protected = match context.try_protected_context() {
                Ok(context) => context,
                Err(error) => {
                    return runtime::finish(finish, runtime::frame_capacity_failure(None, error));
                }
            };
            let candidate = candidate
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .take();
            let Some(checkpoint) = candidate else {
                return runtime::finish(
                    finish,
                    Exit::Die(Defect::from(LibraryDefect::ScopeFinalizerConsumed)),
                );
            };
            match checkpoint.take_suffix() {
                Ok(work) => crate::internal::macro_future::release_work(work, Exit::Success(()))
                    .execute(env, protected, finish),
                Err(_) => runtime::finish(
                    finish,
                    Exit::Die(Defect::from(LibraryDefect::ScopeRegistrationClosed)),
                ),
            }
        })
    }
}

/// Inert typed finalizer descriptor. Layout queries do not invoke the factory;
/// generated configuration can account storage before preparation/native work.
pub struct PreparedReleasePlan<E, R, F>
where
    E: Send + 'static,
    R: Send + Sync + 'static,
    F: Fn() -> Release<E, R> + Send + Sync + 'static,
{
    /// Owned or counted callback captures retained until cleanup dispatch.
    factory: F,
    /// Type witness preserving the result types without owning an additional payload.
    marker: PhantomData<fn() -> (E, R)>,
}
impl<E, R, F> PreparedReleasePlan<E, R, F>
where
    E: Send + 'static,
    R: Send + Sync + 'static,
    F: Fn() -> Release<E, R> + Send + Sync + 'static,
{
    #[must_use]
    /// Creates the value from the supplied owners without starting its deferred business callback.
    pub fn new(factory: F) -> Self {
        Self {
            factory,
            marker: PhantomData,
        }
    }
    #[must_use]
    /// Returns the compiler-derived concrete finalizer callback layout without invoking the factory.
    pub const fn callback_layout(&self) -> Layout {
        Layout::new::<ReleaseOperation<E, R, F>>()
    }
    ///
    /// # Errors
    ///
    /// Returns layout or arithmetic failure if factory-slot demand cannot
    /// be represented.
    pub fn factory_storage_payload(&self) -> Result<Bytes, MemoryError> {
        SlotPool::<F>::storage_bytes(1)
    }
    ///
    /// # Errors
    ///
    /// Propagates selected-region frame-pool layout and allocation failures.
    pub fn frames(
        &self,
        memory: &PreparedMemory<'static>,
        region: RegionId,
        count: usize,
    ) -> Result<FramePool<'static>, MemoryError> {
        memory.frames(region, count, self.callback_layout())
    }
    ///
    /// # Errors
    ///
    /// Propagates selected-region factory-slot preparation and checkout failures.
    pub fn prepare(
        self,
        memory: &PreparedMemory<'static>,
        metadata: RegionId,
    ) -> Result<PreparedRelease<E, R, F>, MemoryError> {
        PreparedRelease::prepare(memory, metadata, self.factory)
    }
}

/// Prepared reusable release factory. Its captures and sharing metadata are in
/// counted storage, not a new Arc hidden in fallible preparation.
pub struct PreparedRelease<E, R, F>
where
    E: Send + 'static,
    R: Send + Sync + 'static,
    F: Fn() -> Release<E, R> + Send + Sync + 'static,
{
    /// Owned or counted callback captures retained until cleanup dispatch.
    factory: SharedSlot<'static, F>,
    /// Type witness preserving the result types without owning an additional payload.
    marker: PhantomData<fn() -> (E, R)>,
}
/// Typed finalizer factory and execution captures retained until release dispatch.
struct ReleaseOperation<E, R, F>
where
    E: Send + 'static,
    R: Send + Sync + 'static,
    F: Fn() -> Release<E, R> + Send + Sync + 'static,
{
    /// Owned or counted callback captures retained until cleanup dispatch.
    factory: SharedSlot<'static, F>,
    /// Retained application environment passed into acquisition or cleanup.
    environment: Arc<R>,
    /// Execution context retained for cleanup dispatch and outcome publication.
    context: Context,
    /// Pre-admitted panic ownership for catching callback construction or execution failure.
    panic: Option<crate::PreparedPanicReservation>,
}
impl<E, R, F> Consume<Finish<(), E>, Step> for ReleaseOperation<E, R, F>
where
    E: Send + 'static,
    R: Send + Sync + 'static,
    F: Fn() -> Release<E, R> + Send + Sync + 'static,
{
    /// Consumes this one-shot transition and transfers its admitted captures into the next cleanup or terminal step.
    fn consume(self, finish: Finish<(), E>) -> Step {
        match catch_unwind(AssertUnwindSafe(|| (self.factory)())) {
            Ok(release) => release.execute(self.environment, self.context, finish),
            Err(payload) => runtime::finish(
                finish,
                Exit::Die(runtime::panic_defect(self.panic, payload)),
            ),
        }
    }
}
impl<E, R, F> PreparedRelease<E, R, F>
where
    E: Send + 'static,
    R: Send + Sync + 'static,
    F: Fn() -> Release<E, R> + Send + Sync + 'static,
{
    ///
    /// # Errors
    ///
    /// Propagates selected-region factory-slot preparation and checkout failures.
    pub fn prepare(
        memory: &PreparedMemory<'static>,
        metadata: RegionId,
        factory: F,
    ) -> Result<Self, MemoryError> {
        let mut factory = Some(factory);
        let values = memory.slots(metadata, 1, |_| factory.take().ok_or(MemoryError::NoSlot))?;
        Ok(Self {
            factory: values.checkout()?.share(),
            marker: PhantomData,
        })
    }
    ///
    /// # Errors
    ///
    /// Returns a memory refusal if any retained ownership handle cannot be copied.
    /// The original owner and its stored state remain unchanged.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            factory: self.factory.try_clone()?,
            marker: PhantomData,
        })
    }
    /// Compiler-derived callback layout; no user-written raw frame layout needed.
    ///
    /// # Errors
    ///
    /// Propagates selected-region frame-pool layout and allocation failures.
    pub fn frames(
        &self,
        memory: &PreparedMemory<'static>,
        region: RegionId,
        count: usize,
    ) -> Result<FramePool<'static>, MemoryError> {
        memory.frames(region, count, Layout::new::<ReleaseOperation<E, R, F>>())
    }
    /// Admit one registration before returning its single-use Effect. A missing
    /// diagnostic slot is a pre-execution error; no mapper or release runs here.
    ///
    /// # Errors
    ///
    /// Propagates scope ownership, panic, callback or registration admission
    /// refusal before returning the lazy registration effect.
    pub fn admit_registration<M>(
        &self,
        scope: PreparedScope<E>,
        on_capacity: M,
    ) -> Result<Effect<(), E, R>, MemoryError>
    where
        M: Fn(MemoryError) -> E + Send + Sync + 'static,
    {
        let release_panic = scope
            .reserve_panic()?
            .ok_or(MemoryError::UnsupportedRunContract)?;
        let mapper_panic = scope
            .reserve_panic()?
            .ok_or(MemoryError::UnsupportedRunContract)?;
        let cleanup_buffer = scope.reserve_cleanup_buffer()?;
        let factory = self.factory.try_clone()?;
        let reservation = scope.callbacks.reserve::<ReleaseOperation<E, R, F>>()?;
        let candidate = Mutex::new(Some((
            scope,
            release_panic,
            mapper_panic,
            cleanup_buffer,
            factory,
            reservation,
        )));
        Ok(Effect::new(move |environment, context, finish| {
            let protected = match context.try_protected_context() {
                Ok(context) => context,
                Err(error) => return failed(finish, error, &on_capacity),
            };
            let candidate = candidate
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .take();
            let Some((scope, release_panic, mapper_panic, cleanup_buffer, factory, reservation)) =
                candidate
            else {
                return runtime::finish(
                    finish,
                    Exit::Die(Defect::from(LibraryDefect::ScopeOutcomeConsumed)),
                );
            };
            let operation = ReleaseOperation {
                factory,
                environment,
                context: protected,
                panic: Some(release_panic),
            };
            let finalizer = Registered::from_prepared(reservation, operation);
            match Scope::<E>::register_inner(&scope.inner, finalizer) {
                Ok(()) => runtime::finish(finish, Exit::Success(())),
                Err(RegistrationError::Full(finalizer)) => {
                    let primary =
                        capacity_outcome_prepared(MemoryError::NoSlot, &on_capacity, mapper_panic);
                    finalizer.execute_with(move |frame| {
                        runtime::continuation_retained(
                            move |cleanup| {
                                runtime::finish(
                                    finish,
                                    crate::cleanup_failures::append_reserved(
                                        primary,
                                        cleanup,
                                        cleanup_buffer,
                                    ),
                                )
                            },
                            frame,
                        )
                    })
                }
                Err(RegistrationError::Closed(finalizer)) => finalizer.execute_with(move |frame| {
                    runtime::continuation_retained(
                        move |cleanup| {
                            runtime::finish(
                                finish,
                                crate::cleanup_failures::append_reserved(
                                    Exit::Die(Defect::from(LibraryDefect::ScopeRegistrationClosed)),
                                    cleanup,
                                    cleanup_buffer,
                                ),
                            )
                        },
                        frame,
                    )
                }),
            }
        }))
    }

    /// Register cleanup work. Refused registration awaits this finalizer
    /// immediately, retaining the mapped capacity failure as primary (the same
    /// ownership rule as closed-scope registration). Resource acquisition still
    /// needs a pre-held abandonment/registration bundle BEFORE native work.
    pub fn register<M>(self, scope: PreparedScope<E>, on_capacity: M) -> Effect<(), E, R>
    where
        M: Fn(MemoryError) -> E + Send + Sync + 'static,
    {
        Effect::new(move |environment, context, finish| {
            let protected = match context.try_protected_context() {
                Ok(context) => context,
                Err(error) => return failed(finish, error, &on_capacity),
            };
            let panic = match scope.reserve_panic() {
                Ok(panic) => panic,
                Err(error) => return failed(finish, error, &on_capacity),
            };
            let cleanup_buffer = match scope.reserve_cleanup_buffer() {
                Ok(buffer) => buffer,
                Err(error) => return failed(finish, error, &on_capacity),
            };
            let factory = match self.factory.try_clone() {
                Ok(factory) => factory,
                Err(error) => {
                    let primary = capacity_outcome(error, &on_capacity);
                    let cleanup_finish = runtime::continuation(move |cleanup| {
                        runtime::finish(
                            finish,
                            crate::cleanup_failures::append_reserved(
                                primary,
                                cleanup,
                                cleanup_buffer,
                            ),
                        )
                    });
                    return match catch_unwind(AssertUnwindSafe(|| (self.factory)())) {
                        Ok(release) => release.execute(environment, protected, cleanup_finish),
                        Err(payload) => runtime::finish(
                            cleanup_finish,
                            Exit::Die(runtime::panic_defect(panic, payload)),
                        ),
                    };
                }
            };
            let operation = ReleaseOperation {
                factory,
                environment,
                context: protected,
                panic,
            };
            let reservation = match scope.callbacks.reserve::<ReleaseOperation<E, R, F>>() {
                Ok(reservation) => reservation,
                Err(error) => {
                    let primary = capacity_outcome(error, &on_capacity);
                    return operation.consume(runtime::continuation(move |cleanup| {
                        runtime::finish(
                            finish,
                            crate::cleanup_failures::append_reserved(
                                primary,
                                cleanup,
                                cleanup_buffer,
                            ),
                        )
                    }));
                }
            };
            let finalizer = Registered::from_prepared(reservation, operation);
            match Scope::<E>::register_inner(&scope.inner, finalizer) {
                Ok(()) => runtime::finish(finish, Exit::Success(())),
                Err(RegistrationError::Full(finalizer)) => {
                    let primary = capacity_outcome(MemoryError::NoSlot, &on_capacity);
                    finalizer.execute_with(move |frame| {
                        runtime::continuation_retained(
                            move |cleanup| {
                                runtime::finish(
                                    finish,
                                    crate::cleanup_failures::append_reserved(
                                        primary,
                                        cleanup,
                                        cleanup_buffer,
                                    ),
                                )
                            },
                            frame,
                        )
                    })
                }
                Err(RegistrationError::Closed(finalizer)) => finalizer.execute_with(move |frame| {
                    runtime::continuation_retained(
                        move |cleanup| {
                            runtime::finish(
                                finish,
                                crate::cleanup_failures::append_reserved(
                                    Exit::Die(Defect::from(LibraryDefect::ScopeRegistrationClosed)),
                                    cleanup,
                                    cleanup_buffer,
                                ),
                            )
                        },
                        frame,
                    )
                }),
            }
        })
    }
}

/// Constructs a failed effect description retaining the supplied failure outcome.
fn failed<A: Send + 'static, E: Send + 'static>(
    finish: Finish<A, E>,
    error: MemoryError,
    mapper: &impl Fn(MemoryError) -> E,
) -> Step {
    runtime::finish(finish, capacity_outcome(error, mapper))
}
/// Maps storage refusal into the declared application error channel, retaining mapper panics as defects.
fn capacity_outcome<A, E>(error: MemoryError, mapper: &impl Fn(MemoryError) -> E) -> Exit<A, E> {
    catch_unwind(AssertUnwindSafe(|| mapper(error)))
        .map_or_else(|panic| Exit::Die(Defect::from_panic(panic)), Exit::Fail)
}

/// Maps capacity refusal using the pre-admitted panic diagnostic rather than fabricating an application error.
fn capacity_outcome_prepared<A, E>(
    error: MemoryError,
    mapper: &impl Fn(MemoryError) -> E,
    panic: crate::PreparedPanicReservation,
) -> Exit<A, E> {
    capacity_outcome_with(error, mapper, Some(panic))
}
/// Invokes the selected capacity mapper and retains any mapper panic through the supplied diagnostic authority.
fn capacity_outcome_with<A, E>(
    error: MemoryError,
    mapper: &impl Fn(MemoryError) -> E,
    panic: Option<crate::PreparedPanicReservation>,
) -> Exit<A, E> {
    catch_unwind(AssertUnwindSafe(|| mapper(error))).map_or_else(
        |payload| Exit::Die(runtime::panic_defect(panic, payload)),
        Exit::Fail,
    )
}
