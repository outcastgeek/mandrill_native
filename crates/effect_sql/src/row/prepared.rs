//! Concrete future and completion storage for regional row programs.
use super::{Exit, Future, PhantomData, Pin, RowContext, RowError, SharedFrameValue, TursoRow};
use effect::memory::{
    ErasedSharedFrame, FramePool, PinnedValue, PreparedMemory, PreparedScopedUnitFutureReservation,
    PreparedUnitFuture, RegionId, SharedSlot, SlotPool,
};
use effect::prepared_provider::PlainWorker;
use futures_util::lock::Mutex;
use std::alloc::Layout;
use std::task::{Context, Poll};

/// Refusal before a prepared row program starts, preserving invalid decoder versus memory causes.
#[derive(Debug)]
pub(super) enum RowAdmissionError {
    InvalidDecoder,
    Memory(effect::memory::MemoryError),
}
impl RowAdmissionError {
    /// Convert admission refusal to the public row-decoder error without allocating diagnostics.
    pub(super) const fn into_row_error(self) -> RowError {
        match self {
            Self::InvalidDecoder => RowError::InvalidDecoder,
            Self::Memory(error) => RowError::Memory(error),
        }
    }
}

/// Shared completion slot populated by the concrete driver and consumed by `RegionalRun`.
type Output<A> = Mutex<Option<Exit<A, RowError>>>;
/// Erased dispatch retaining one native row in the program's prepared frame storage.
type OwnRow =
    fn(&ErasedSharedFrame, TursoRow) -> Result<SharedFrameValue<TursoRow>, RowAdmissionError>;
/// Erased dispatch starting a concrete prepared row future with its owned row context.
type Start<A, R> =
    fn(&ErasedSharedFrame, RowContext<R>) -> Result<RegionalRun<A>, RowAdmissionError>;

/// Type-erased prepared program retaining its concrete factory and dispatch functions.
pub(super) struct RegionalProgram<A: Send + 'static, R: Send + Sync + 'static> {
    /// Retained type-erased concrete backend capture.
    owner: ErasedSharedFrame,
    /// Erased dispatch initializing a concrete prepared row invocation.
    start: Start<A, R>,
    /// Erased dispatch retaining a native row in prepared backing.
    own_row: OwnRow,
    /// Prepared scoped execution authority shared by concrete row invocations.
    execution: fn(
        &ErasedSharedFrame,
    ) -> Result<&effect::PreparedScopedExecution<RowError>, RowAdmissionError>,
}
/// Concrete factory and all future, driver, row, and completion storage prepared for it.
struct Backend<A: Send + 'static, R, F> {
    /// Concrete user factory invoked only after run backing has been admitted.
    factory: F,
    /// Prepared scoped execution authority shared by concrete row invocations.
    execution: effect::PreparedScopedExecution<RowError>,
    /// Prepared row-owner frames retained before calling the user factory.
    rows: FramePool<'static>,
    /// Stable pinned backing holding the concrete pending future.
    pending: FramePool<'static>,
    /// Prepared driver frames polling the concrete user future.
    drivers: FramePool<'static>,
    /// Prepared completion slots shared by drivers and result consumers.
    outputs: SlotPool<'static, Output<A>>,
    /// Generic environment relationship without a runtime environment payload.
    marker: PhantomData<fn() -> R>,
}
/// Pinned concrete future and shared completion output; a terminal result waits until publication succeeds.
struct Driver<P: Future + Send + 'static, A: Send + 'static> {
    /// Stable pinned backing holding the concrete pending future.
    pending: PinnedValue<'static, P>,
    /// Shared completion cell retaining the terminal row exit until consumed.
    output: SharedSlot<'static, Output<A>>,
    /// Terminal exit retained locally while completion publication is temporarily busy.
    result: Option<Exit<A, RowError>>,
}
// Only pending is pinned, through PinnedValue's stable projection. A terminal
// result is never exposed through a pin projection and may move to its slot.
impl<P: Future + Send + 'static, A: Send + 'static> Unpin for Driver<P, A> {}
impl<P, A> Future for Driver<P, A>
where
    P: Future<Output = Result<A, Exit<A, RowError>>> + Send + 'static,
    A: Send + 'static,
{
    type Output = ();
    fn poll(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<()> {
        let this = self.get_mut();
        if this.result.is_none() {
            let result = match Pin::new(&mut this.pending).poll(cx) {
                Poll::Pending => return Poll::Pending,
                Poll::Ready(Ok(value)) => Exit::Success(value),
                Poll::Ready(Err(exit)) => exit,
            };
            this.result = Some(result);
        }
        let Some(mut output) = this.output.try_lock() else {
            cx.waker().wake_by_ref();
            return Poll::Pending;
        };
        let previous = std::mem::replace(&mut *output, this.result.take());
        drop(output);
        drop(previous);
        Poll::Ready(())
    }
}

/// Prepared erased driver paired with its output slot, retaining both through completion or drop.
pub(super) struct RegionalRun<A: Send + 'static> {
    /// Prepared erased driver polled until output publication completes.
    driver: PreparedUnitFuture,
    /// Shared completion cell retaining the terminal row exit until consumed.
    output: SharedSlot<'static, Output<A>>,
}
impl<A: Send + 'static> Unpin for RegionalRun<A> {}
impl<A: Send + 'static> Future for RegionalRun<A> {
    type Output = Exit<A, RowError>;
    fn poll(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Self::Output> {
        let this = self.get_mut();
        if Pin::new(&mut this.driver).poll(cx).is_pending() {
            return Poll::Pending;
        }
        let Some(mut output) = this.output.try_lock() else {
            cx.waker().wake_by_ref();
            return Poll::Pending;
        };
        let value = output.take();
        drop(output);
        value.map_or_else(
            || Poll::Ready(Exit::Fail(RowError::InvalidDecoder)),
            Poll::Ready,
        )
    }
}
impl<A: Send + 'static> Drop for RegionalRun<A> {
    fn drop(&mut self) {
        let value = self.output.try_lock().and_then(|mut output| output.take());
        drop(value);
    }
}

impl<A: Send + 'static, R: Send + Sync + 'static> RegionalProgram<A, R> {
    /// Exact region and partition bytes required by [`RegionalProgram::prepare`] for `runs`.
    pub(super) fn demand<F, P>(
        runs: usize,
    ) -> Result<super::PreparedRowDecoderDemand, effect::memory::MemoryError>
    where
        F: Fn(RowContext<R>) -> P + Send + Sync + 'static,
        P: Future<Output = Result<A, Exit<A, RowError>>> + Send + 'static,
    {
        let row_layout = Layout::new::<TursoRow>();
        let pending_layout = Layout::new::<P>();
        let driver_layout = PreparedScopedUnitFutureReservation::<
            Driver<P, A>,
            PlainWorker,
            ErasedSharedFrame,
        >::layout();
        let backend_layout = Layout::new::<Backend<A, R, F>>();

        let region_bytes = FramePool::storage_bytes(runs, row_layout)?
            .checked_add(FramePool::storage_bytes(runs, pending_layout)?)?
            .checked_add(FramePool::storage_bytes(runs, driver_layout)?)?
            .checked_add(SlotPool::<Output<A>>::storage_bytes(runs)?)?
            .checked_add(FramePool::storage_bytes(1, backend_layout)?)?;

        let partition_bytes = crate::demand_math::frame_pool_partition_bytes(runs, row_layout)?
            .checked_add(crate::demand_math::frame_pool_partition_bytes(
                runs,
                pending_layout,
            )?)?
            .checked_add(crate::demand_math::frame_pool_partition_bytes(
                runs,
                driver_layout,
            )?)?
            .checked_add(crate::demand_math::slot_pool_partition_bytes::<Output<A>>(
                runs,
            )?)?
            .checked_add(crate::demand_math::frame_pool_partition_bytes(
                1,
                backend_layout,
            )?)?;

        Ok(super::PreparedRowDecoderDemand {
            region_bytes,
            partition_bytes,
        })
    }

    /// Prepare concrete factory and run backing before any row invocation is admitted.
    pub(super) fn prepare<F, P>(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        runs: usize,
        execution: &effect::PreparedScopedExecution<RowError>,
        factory: F,
    ) -> Result<Self, effect::memory::MemoryError>
    where
        F: Fn(RowContext<R>) -> P + Send + Sync + 'static,
        P: Future<Output = Result<A, Exit<A, RowError>>> + Send + 'static,
    {
        fn start<A, R, F, P>(
            owner: &ErasedSharedFrame,
            context: RowContext<R>,
        ) -> Result<RegionalRun<A>, RowAdmissionError>
        where
            A: Send + 'static,
            R: Send + Sync + 'static,
            F: Fn(RowContext<R>) -> P + Send + Sync + 'static,
            P: Future<Output = Result<A, Exit<A, RowError>>> + Send + 'static,
        {
            let backend = owner
                .downcast_ref::<Backend<A, R, F>>()
                .ok_or(RowAdmissionError::InvalidDecoder)?;
            // Every concrete pending/completion owner and retained footer is
            // admitted before the user factory can run or consume captures.
            let pending = backend
                .pending
                .reserve::<P>()
                .map_err(RowAdmissionError::Memory)?;
            let driver = PreparedScopedUnitFutureReservation::<
                Driver<P, A>,
                PlainWorker,
                ErasedSharedFrame,
            >::reserve(&backend.drivers)
            .map_err(RowAdmissionError::Memory)?;
            let output = backend
                .outputs
                .checkout()
                .map_err(RowAdmissionError::Memory)?
                .share();
            let driver_output = output.try_clone().map_err(RowAdmissionError::Memory)?;
            let retained = owner.try_clone().map_err(RowAdmissionError::Memory)?;
            let future = (backend.factory)(context);
            let pending = pending.initialize(future);
            Ok(RegionalRun {
                driver: driver.initialize(
                    Driver {
                        pending,
                        output: driver_output,
                        result: None,
                    },
                    PlainWorker,
                    retained,
                ),
                output,
            })
        }
        fn own_row<A, R, F>(
            owner: &ErasedSharedFrame,
            row: TursoRow,
        ) -> Result<SharedFrameValue<TursoRow>, RowAdmissionError>
        where
            A: Send + 'static,
            R: Send + Sync + 'static,
            F: Send + Sync + 'static,
        {
            let backend = owner
                .downcast_ref::<Backend<A, R, F>>()
                .ok_or(RowAdmissionError::InvalidDecoder)?;
            let reservation = backend
                .rows
                .reserve::<TursoRow>()
                .map_err(RowAdmissionError::Memory)?;
            Ok(reservation.initialize_shared(row))
        }
        fn execution_for<A, R, F>(
            owner: &ErasedSharedFrame,
        ) -> Result<&effect::PreparedScopedExecution<RowError>, RowAdmissionError>
        where
            A: Send + 'static,
            R: Send + Sync + 'static,
            F: Send + Sync + 'static,
        {
            owner
                .downcast_ref::<Backend<A, R, F>>()
                .map(|backend| &backend.execution)
                .ok_or(RowAdmissionError::InvalidDecoder)
        }
        let rows = memory.frames(region, runs, Layout::new::<TursoRow>())?;
        let pending = memory.frames(region, runs, Layout::new::<P>())?;
        let drivers = memory.frames(region, runs, PreparedScopedUnitFutureReservation::<Driver<P, A>, PlainWorker, ErasedSharedFrame>::layout())?;
        let outputs = memory.slots(region, runs, |_| Ok(Mutex::new(None)))?;
        let descriptors = memory.frames(region, 1, Layout::new::<Backend<A, R, F>>())?;
        let owner = descriptors
            .reserve::<Backend<A, R, F>>()?
            .initialize_shared(Backend {
                factory,
                execution: execution.try_clone()?,
                rows,
                pending,
                drivers,
                outputs,
                marker: PhantomData,
            })
            .into_erased();
        Ok(Self {
            owner,
            start: start::<A, R, F, P>,
            own_row: own_row::<A, R, F>,
            execution: execution_for::<A, R, F>,
        })
    }
    /// Retain the concrete program capture and copy its dispatch pointers without rebuilding backing.
    pub(super) fn try_clone(&self) -> Result<Self, effect::memory::MemoryError> {
        Ok(Self {
            owner: self.owner.try_clone()?,
            start: self.start,
            own_row: self.own_row,
            execution: self.execution,
        })
    }
    /// Borrow scoped execution authority from the retained concrete backend.
    pub(super) fn execution(
        &self,
    ) -> Result<&effect::PreparedScopedExecution<RowError>, RowAdmissionError> {
        (self.execution)(&self.owner)
    }
    /// Transfer a native row into this program's prepared row frame.
    pub(super) fn own_row(
        &self,
        row: TursoRow,
    ) -> Result<SharedFrameValue<TursoRow>, RowAdmissionError> {
        (self.own_row)(&self.owner, row)
    }
    /// Reserve and initialize a concrete future, driver, and output slot for one row context.
    pub(super) fn start(
        &self,
        context: RowContext<R>,
    ) -> Result<RegionalRun<A>, RowAdmissionError> {
        (self.start)(&self.owner, context)
    }
}
