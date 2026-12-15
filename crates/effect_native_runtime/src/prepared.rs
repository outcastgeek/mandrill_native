//! Native parent/service drain integrated with the typed physical backend.
use effect::memory::{FramePool, FrameReservation, MemoryError, PreparedMemory, RegionId};
use effect::prepared_provider::{
    PreparedCancellation, PreparedExecutionLease, PreparedProvider, PreparedReceipt,
    PreparedSubmission, PreparedSubmitError, PreparedSubmitter, ProviderBudget,
    ProviderNativeEnvelope, ProviderRefusal, ProviderStartupError, ProviderWorkerContext,
    ProviderWorkingSet,
};
use native_async_runtime::{AdmissionError, PreparedOperation, RuntimeHandle};
use std::future::Future;
use std::pin::Pin;
use std::task::{Context, Poll};

#[derive(Clone)]
/// Retains the native runtime context entered by each prepared provider worker.
struct NativeContext(
    #[doc = "Caller-selected runtime owner retained for native worker context entry."]
    RuntimeHandle,
);
impl ProviderWorkerContext for NativeContext {
    /// Scoped native runtime entry restored when the worker finishes the current operation.
    type Guard<'a> = native_async_runtime::PreparedRuntimeGuard<'a>;
    /// Enter the retained runtime on the current prepared worker and return its restoration guard.
    fn enter(&self) -> Self::Guard<'_> {
        self.0.enter_prepared_worker()
    }
    /// Retain another worker-local handle to the selected native runtime.
    fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(self.clone())
    }
}

/// The create callback runs on the native-compatible worker, not on the
/// submitting thread.
///
/// Its concrete future is initialized in place on first
/// poll and never moved after pinning. The separate execution lease retains
/// native drain through future/capture drop and completion notification,
/// independently of a cancelled/dropped receiver or retained result owner.
pub struct PreparedNativeWork<C, F> {
    /// Native future initialized at its final pinned address on first poll.
    future: Option<F>,
    /// One-shot future constructor deferred until first poll on the compatible worker.
    create: Option<C>,
    /// Cancellation capability forwarded to the owned operation.
    cancellation: Option<PreparedCancellation>,
}
impl<C, F, T> Future for PreparedNativeWork<C, F>
where
    C: FnOnce(PreparedCancellation) -> F,
    F: Future<Output = T>,
{
    /// Completion value produced by polling this prepared future.
    type Output = T;
    /// Advance the pinned native operation and return its terminal value only when the underlying future is ready.
    fn poll(self: Pin<&mut Self>, context: &mut Context<'_>) -> Poll<T> {
        // SAFETY: future is the only structurally pinned field. We install it
        // before exposing Pin and never remove/move it, including on Ready.
        // Other fields are not exposed through pinned projections.
        let this = unsafe { self.get_unchecked_mut() };
        if this.future.is_none()
            && let (Some(create), Some(cancellation)) =
                (this.create.take(), this.cancellation.take())
        {
            this.future = Some(create(cancellation));
        }
        this.future.as_mut().map_or_else(
            || Poll::Pending,
            // SAFETY: Some(F) was initialized at its final pinned address above.
            |future| unsafe { Pin::new_unchecked(future) }.poll(context),
        )
    }
}

/// Separate prepared shutdown boundary.
///
/// Native `RuntimeOwner` stop/drain also
/// observes its accepted work via the existing parent/service permits. Keep
/// both owners alive through settlement; stop prepared submissions before
/// destroying the native runtime. Retained results can outlive both drains.
pub struct PreparedNativeTasks<C: 'static, F: 'static, T: 'static, D: 'static> {
    /// Prepared worker provider retaining physical task storage and shutdown authority.
    provider: PreparedProvider<PreparedNativeWork<C, F>, T, D>,
    /// Native provider object or runtime handle retained by the adapter.
    native: RuntimeHandle,
    /// Frame pool provisioned for native parent and service settlement leases.
    settlements: FramePool<'static>,
}
impl<C, F, T, D> PreparedNativeTasks<C, F, T, D>
where
    C: FnOnce(PreparedCancellation) -> F + Send + 'static,
    F: Future<Output = T> + Send + 'static,
    T: Send + 'static,
    D: ProviderWorkingSet,
{
    ///
    /// # Errors
    /// Returns a startup error if the native runtime has fewer than two workers,
    /// regional storage or its layout is refused, or physical worker startup fails.
    pub fn prepare(
        native: RuntimeHandle,
        memory: &PreparedMemory<'static>,
        region: RegionId,
        capacity: usize,
        envelope: ProviderNativeEnvelope,
    ) -> Result<Self, ProviderStartupError> {
        if native.worker_count() <= std::num::NonZeroUsize::MIN.get() {
            return Err(ProviderStartupError::Reservation(
                ProviderRefusal::InsufficientWorkers,
            ));
        }
        let settlements = memory.frames(
            region,
            capacity,
            std::alloc::Layout::new::<PreparedOperation>(),
        )?;
        let provider = PreparedProvider::prepare_with_context(
            memory,
            region,
            capacity,
            envelope,
            NativeContext(native.clone()),
        )?;
        Ok(Self {
            provider,
            native,
            settlements,
        })
    }
    ///
    /// # Errors
    /// Returns the actual memory refusal if physical submission or settlement
    /// storage cannot be retained.
    pub fn submitter(&self) -> Result<PreparedNativeSubmitter<C, F, T, D>, MemoryError> {
        Ok(PreparedNativeSubmitter {
            physical: self.provider.submitter()?,
            native: self.native.clone(),
            settlements: self.settlements.try_clone()?,
        })
    }
    /// Close prepared task admission while allowing accepted native work to settle.
    pub fn stop(&self) {
        self.provider.stop();
    }
    /// Join the prepared workers after their accepted work and completion notifications settle.
    pub fn join(&mut self) {
        self.provider.join();
    }
    #[must_use]
    /// Borrow the prepared workers’ recorded panic diagnostics.
    pub const fn worker_panics(&self) -> &effect::prepared_provider::ProviderWorkerPanics {
        self.provider.worker_panics()
    }
    /// Inline region demand plus exact native parent/service settlement frames;
    /// excludes region allocator overhead and separately budgeted native domains.
    ///
    /// # Errors
    /// Returns an invalid-layout or arithmetic-overflow error if the requested
    /// task, worker, or settlement layouts cannot be represented.
    pub fn storage_bytes(
        capacity: usize,
        workers: usize,
    ) -> Result<effect::memory::Bytes, MemoryError> {
        PreparedProvider::<PreparedNativeWork<C, F>, T, D>::storage_bytes(capacity, workers)?
            .checked_add(FramePool::storage_bytes(
                capacity,
                std::alloc::Layout::new::<PreparedOperation>(),
            )?)
    }
}

/// Retained submission capability sharing physical task storage and native settlement frames.
pub struct PreparedNativeSubmitter<C: 'static, F: 'static, T: 'static, D: 'static> {
    /// Prepared physical task reservation or submitter retained until settlement.
    physical: PreparedSubmitter<PreparedNativeWork<C, F>, T, D>,
    /// Native provider object or runtime handle retained by the adapter.
    native: RuntimeHandle,
    /// Frame pool provisioned for native parent and service settlement leases.
    settlements: FramePool<'static>,
}
#[derive(Debug)]
/// Admission refusal identifying whether physical preparation or native runtime admission failed.
pub enum PreparedNativeRefusal {
    /// Physical task or settlement-frame preparation refused admission.
    Physical(#[doc = "Original typed cause retained for this failure."] ProviderRefusal),
    /// Native parent or service admission refused the prepared task.
    Native(#[doc = "Original typed cause retained for this failure."] AdmissionError),
}
/// Uncommitted task reservation retaining both native permits and physical storage until submission or rollback.
pub struct PreparedNativeSubmission<C: 'static, F: 'static, T: 'static, D: 'static> {
    /// Native prepared operation retaining parent and service permits.
    operation: PreparedOperation,
    /// Reserved frame retaining the native operation through task settlement.
    settlement: FrameReservation<'static, PreparedOperation>,
    // Rust drops fields in declaration order. Release native parent/service
    // permits and settlement-frame rollback before the physical preparation
    // owner decrements preparing and wakes provider shutdown.
    /// Prepared physical task reservation or submitter retained until settlement.
    physical: PreparedSubmission<PreparedNativeWork<C, F>, T, D>,
}
impl<C, F, T, D> PreparedNativeSubmitter<C, F, T, D> {
    ///
    /// # Errors
    /// Returns the actual memory refusal if physical submission or settlement
    /// storage cannot be retained.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            physical: self.physical.try_clone()?,
            native: self.native.clone(),
            settlements: self.settlements.try_clone()?,
        })
    }
    #[must_use]
    /// Count physical tasks whose reservations or retained results still occupy provider storage.
    pub fn active(&self) -> usize {
        self.physical.active()
    }
    /// All physical cells precede native admission and either refusal rolls back
    /// the entire reservation. Neither callback nor future has been built yet.
    ///
    /// # Errors
    /// Returns a physical refusal for task or settlement storage exhaustion,
    /// or native admission refusal when the runtime is full or stopping.
    pub fn reserve(&self) -> Result<PreparedNativeSubmission<C, F, T, D>, PreparedNativeRefusal> {
        let physical = self
            .physical
            .reserve()
            .map_err(PreparedNativeRefusal::Physical)?;
        let settlement = self
            .settlements
            .reserve::<PreparedOperation>()
            .map_err(|error| PreparedNativeRefusal::Physical(error.into()))?;
        let operation = self
            .native
            .reserve_prepared()
            .map_err(PreparedNativeRefusal::Native)?;
        Ok(PreparedNativeSubmission {
            operation,
            settlement,
            physical,
        })
    }
}
impl<C, F, T, D> PreparedNativeSubmission<C, F, T, D>
where
    C: FnOnce(PreparedCancellation) -> F + Send + 'static,
    F: Future<Output = T> + Send + 'static,
    T: Send + 'static,
    D: ProviderWorkingSet,
{
    ///
    /// # Errors
    /// Returns a budget error from the supplied budget callback or a physical
    /// submission refusal before the captures are accepted.
    pub fn submit<X>(
        self,
        budget: impl FnOnce() -> Result<ProviderBudget<D>, X>,
        captures: impl FnOnce(&D) -> C,
    ) -> Result<PreparedReceipt<PreparedNativeWork<C, F>, T, D>, PreparedSubmitError<X>> {
        let operation = self.operation;
        self.physical
            .with_execution_lease(PreparedExecutionLease::new(self.settlement, operation))
            .submit(budget, move |budget, cancellation| PreparedNativeWork {
                future: None,
                create: Some(captures(budget)),
                cancellation: Some(cancellation),
            })
    }
}
