//! Explicit native staging and decoded output for the normal non-atomic query.
//!
//! Native execution ordering is shared with the kernel fetch/drain protocol.
use crate::{
    NativeSession, PreparedSqlRows, PreparedSqlRowsBuilder, PreparedSqlRowsCapacity,
    PreparedSqlRowsPool, RowDecoder, SqlError, SqlStatement,
};
use effect::memory::{Bytes, MemoryError, PreparedMemory, RegionId};
use effect::{
    CleanupFailure, CleanupFailures, Exit, PreparedCleanupConfig, PreparedExitMapper,
    PreparedPanicPool, PreparedPanicReservation,
};
use futures_util::FutureExt;
use sqlx::TursoRow;
use std::{
    ops::Deref,
    panic::{AssertUnwindSafe, catch_unwind},
};

/// Exact panic diagnostic slots reserved per admitted query run
/// (`factory_panic`, `work_panic`, `retirement_panic`, `close_panic`,
/// `close_rollback`, `close_settle`, `close_dispose`).
pub const QUERY_PANIC_SLOTS_PER_RUN: usize = 7;

/// Exact cleanup failure buffers reserved per admitted query run
/// (`PreparedExitMapper::cleanup_buffers_per_mapping()` plus one `CleanupFailures` buffer).
pub const QUERY_CLEANUP_BUFFERS_PER_RUN: usize =
    PreparedExitMapper::<SqlError>::cleanup_buffers_per_mapping() + 1;

/// Exact upfront region, partition, panic-slot, and cleanup-buffer demand for [`PreparedSqlQueryMemory`].
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct PreparedSqlQueryDemand {
    /// Requested native staging and decoded output region bytes (excluding allocator overhead).
    pub region_bytes: Bytes,
    /// Worst-case partition bytes (including allocator headers and alignment slack) for both pools in one region.
    pub partition_bytes: Bytes,
    /// Panic diagnostic slots reserved per simultaneous query run.
    pub panic_slots_per_run: usize,
    /// Total panic diagnostic slots required for `runs` simultaneous query runs.
    pub total_panic_slots: usize,
    /// Cleanup failure buffers reserved per simultaneous query run.
    pub cleanup_buffers_per_run: usize,
    /// Total cleanup failure buffers required for `runs` simultaneous query runs.
    pub total_cleanup_buffers: usize,
}

/// Independent caller limits; staging completes before the first row decoder.
#[derive(Clone, Copy, Debug)]
pub struct PreparedSqlQueryCapacity {
    /// Maximum simultaneously retained native/output vector pairs.
    pub runs: usize,
    /// Maximum staged native rows before any row decoder runs.
    pub native_rows: usize,
    /// Maximum decoded values retained by one query output.
    pub decoded_rows: usize,
}
impl PreparedSqlQueryCapacity {
    /// Exact upfront region, partition, panic-slot, and cleanup-buffer demand for this query capacity.
    ///
    /// # Errors
    /// Returns a memory error if any layout, byte count, or slot multiplication overflows.
    pub fn demand<A: Send + 'static>(self) -> Result<PreparedSqlQueryDemand, MemoryError> {
        let native_cap = PreparedSqlRowsCapacity {
            outputs: self.runs,
            rows_per_output: self.native_rows,
        };
        let output_cap = PreparedSqlRowsCapacity {
            outputs: self.runs,
            rows_per_output: self.decoded_rows,
        };
        let region_bytes = native_cap
            .demand::<TursoRow>()?
            .checked_add(output_cap.demand::<A>()?)?;
        let partition_bytes = native_cap
            .partition_demand::<TursoRow>()?
            .checked_add(output_cap.partition_demand::<A>()?)?;
        let total_panic_slots = self
            .runs
            .checked_mul(QUERY_PANIC_SLOTS_PER_RUN)
            .ok_or(MemoryError::ArithmeticOverflow)?;
        let total_cleanup_buffers = self
            .runs
            .checked_mul(QUERY_CLEANUP_BUFFERS_PER_RUN)
            .ok_or(MemoryError::ArithmeticOverflow)?;
        Ok(PreparedSqlQueryDemand {
            region_bytes,
            partition_bytes,
            panic_slots_per_run: QUERY_PANIC_SLOTS_PER_RUN,
            total_panic_slots,
            cleanup_buffers_per_run: QUERY_CLEANUP_BUFFERS_PER_RUN,
            total_cleanup_buffers,
        })
    }

    /// Exact worst-case partition bytes (including allocator headers and alignment slack)
    /// for preparing both staging and decoded output pools in one shared region.
    ///
    /// # Errors
    /// Returns a memory error if any layout or summed partition byte count overflows.
    pub fn partition_demand<A: Send + 'static>(self) -> Result<Bytes, MemoryError> {
        self.demand::<A>().map(|demand| demand.partition_bytes)
    }
}
/// One already prepared group. No query builds a caller `Arc` or grows a vector.
pub struct PreparedSqlQueryMemory<A: Send + 'static> {
    /// Preadmitted native staging storage retained until ordered row retirement.
    native: PreparedSqlRowsPool<TursoRow>,
    /// Preadmitted decoded output storage returned only after query settlement.
    output: PreparedSqlRowsPool<A>,
    /// Retained panic diagnostic pool used to admit all guarded query phases.
    panics: PreparedPanicPool,
    /// Retained cleanup backing used to preserve failures without fallback allocation.
    cleanup: PreparedCleanupConfig<SqlError>,
}
impl<A: Send + 'static> PreparedSqlQueryMemory<A> {
    /// Exact upfront region, partition, panic-slot, and cleanup-buffer demand for `capacity`.
    ///
    /// # Errors
    /// Returns a memory error if any layout, byte count, or slot multiplication overflows.
    pub fn demand(
        capacity: PreparedSqlQueryCapacity,
    ) -> Result<PreparedSqlQueryDemand, MemoryError> {
        capacity.demand::<A>()
    }

    /// Exact worst-case partition bytes (including allocator headers and alignment slack)
    /// for preparing `capacity` in one shared region.
    ///
    /// # Errors
    /// Returns a memory error if any layout or summed partition byte count overflows.
    pub fn partition_demand(capacity: PreparedSqlQueryCapacity) -> Result<Bytes, MemoryError> {
        capacity.partition_demand::<A>()
    }

    ///
    /// # Errors
    /// Returns a memory error if staging/output storage cannot be prepared or the panic and cleanup owners cannot be retained.
    /// Prepare native staging and decoded output vectors and retain diagnostic owners.
    pub fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        capacity: PreparedSqlQueryCapacity,
        panics: &PreparedPanicPool,
        cleanup: &PreparedCleanupConfig<SqlError>,
    ) -> Result<Self, MemoryError> {
        Ok(Self {
            native: crate::sql! {prepared_rows;memory:memory,region:region,capacity:PreparedSqlRowsCapacity {
                outputs:capacity.runs,rows_per_output:capacity.native_rows,
            },}?,
            output: crate::sql! {prepared_rows;memory:memory,region:region,capacity:PreparedSqlRowsCapacity {
                outputs:capacity.runs,rows_per_output:capacity.decoded_rows,
            },}?,
            panics: panics.try_clone()?,
            cleanup: cleanup.try_clone()?,
        })
    }
    ///
    /// # Errors
    /// Returns a retention error if any selected row, panic, or cleanup owner cannot be retained.
    /// Retain the existing prepared backing and diagnostic authorities without copying rows.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            native: self.native.try_clone()?,
            output: self.output.try_clone()?,
            panics: self.panics.try_clone()?,
            cleanup: self.cleanup.try_clone()?,
        })
    }
    /// Reserve staging, output, panic capture, and cleanup backing before invoking user work.
    pub(crate) fn admit(&self) -> Result<QueryAdmission<A>, MemoryError> {
        let native = self.native.reserve()?;
        let output = self.output.reserve()?;
        let mapper = effect::effect_future! { exit_mapper_admit; cleanup: &self.cleanup, }?;
        // Distinct actual reservations cover factory invocation, asynchronous
        // work, ordered retirement, and native close; none has a heap fallback.
        let [
            Some(factory_panic),
            Some(work_panic),
            Some(retirement_panic),
            Some(close_panic),
            Some(close_rollback),
            Some(close_settle),
            Some(close_dispose),
        ] = self
            .panics
            .try_reserve_group::<QUERY_PANIC_SLOTS_PER_RUN>()?
        else {
            return Err(MemoryError::NoSlot);
        };
        let failures = self.cleanup.reserve_failures()?;
        Ok(QueryAdmission {
            native,
            output,
            mapper,
            factory_panic,
            work_panic,
            retirement_panic,
            close_panic,
            close_rollback,
            close_settle,
            close_dispose,
            failures,
        })
    }
}
/// Move-only reservations for one query, including every guarded cleanup phase.
pub struct QueryAdmission<A: Send + 'static> {
    /// Preadmitted native staging storage retained until ordered row retirement.
    native: PreparedSqlRowsBuilder<TursoRow>,
    /// Preadmitted decoded output storage returned only after query settlement.
    output: PreparedSqlRowsBuilder<A>,
    /// Preadmitted mapper preserving the primary query outcome through cleanup.
    mapper: PreparedExitMapper<SqlError>,
    /// Panic diagnostic reserved before invoking the statement factory.
    factory_panic: PreparedPanicReservation,
    /// Panic diagnostic reserved for native query work and decoding.
    work_panic: PreparedPanicReservation,
    /// Panic diagnostic reserved for staged row and output retirement.
    retirement_panic: PreparedPanicReservation,
    /// Panic diagnostic reserved for the outer session-close boundary.
    close_panic: PreparedPanicReservation,
    /// Panic diagnostic reserved for close-time rollback.
    close_rollback: PreparedPanicReservation,
    /// Panic diagnostic reserved for close-time native settlement.
    close_settle: PreparedPanicReservation,
    /// Panic diagnostic reserved for native connection disposal.
    close_dispose: PreparedPanicReservation,
    /// Prepared cleanup failure sequence retaining secondary failures.
    failures: CleanupFailures<SqlError>,
}

/// Native rows stay in fetch order while staging. Reverse once before popping
/// so decode and early-retirement order match the former `Vec`/blocks protocol.
struct NativeStage {
    /// Fixed native or decoded row backing retained by this query state.
    rows: PreparedSqlRowsBuilder<TursoRow>,
    /// Whether row storage has been reversed for fetch-order consumption or retirement.
    reversed: bool,
}
impl NativeStage {
    /// Start staging in fetch order; reversal is deferred until consumption or retirement.
    const fn new(rows: PreparedSqlRowsBuilder<TursoRow>) -> Self {
        Self {
            rows,
            reversed: false,
        }
    }
    /// Return rows in fetch order by reversing the fixed vector once before popping.
    fn pop(&mut self) -> Option<TursoRow> {
        if !self.reversed {
            self.rows.reverse();
            self.reversed = true;
        }
        self.rows.pop()
    }
}
impl Drop for NativeStage {
    /// Reverse unconsumed native rows so the backing retires them in fetch order.
    fn drop(&mut self) {
        if !self.reversed {
            self.rows.reverse();
        }
    }
}
/// Drain native execution into fixed staging before decoding; map exhausted staging to a row limit.
async fn stage_native(
    session: &NativeSession,
    statement: SqlStatement,
    rows: PreparedSqlRowsBuilder<TursoRow>,
) -> effect::Exit<NativeStage, SqlError> {
    let limit = rows.capacity();
    let mut full = false;
    let result = session
        .read_query_rows(
            statement,
            move || NativeStage::new(rows),
            |stage, row| {
                stage.rows.try_push(row).map_err(|rejected| {
                    // Match the old loop: produced/rejected row retires first, then
                    // rows=Err retires previous rows, then later SQL is still drained.
                    full = true;
                    drop(rejected);
                    MemoryError::NoSlot
                })
            },
        )
        .await;
    match result {
        Err(SqlError::Memory(MemoryError::NoSlot)) if full => {
            effect::Exit::Fail(SqlError::RowLimit { limit })
        }
        Err(error) => error.into_exit(),
        Ok(native) => effect::Exit::Success(native),
    }
}

/// The same affine output lease with normal `Vec` iteration and retirement order.
/// No extra control allocation is introduced by this wrapper.
pub struct PreparedSqlQueryRows<A: Send + 'static> {
    /// Fixed native or decoded row backing retained by this query state.
    rows: PreparedSqlRows<A>,
    /// Whether row storage has been reversed for fetch-order consumption or retirement.
    reversed: bool,
}
impl<A: Send + 'static> Deref for PreparedSqlQueryRows<A> {
    /// Slice of rows in their current logical publication order.
    type Target = [A];
    /// Expose the prepared query rows through the slice view.
    fn deref(&self) -> &[A] {
        self.rows.as_slice()
    }
}
impl<A: Send + 'static> PreparedSqlQueryRows<A> {
    #[must_use]
    /// Borrow decoded rows in query order for the lifetime of this output lease.
    pub fn as_slice(&self) -> &[A] {
        self.rows.as_slice()
    }
}
impl<A: Send + 'static> Drop for PreparedSqlQueryRows<A> {
    /// Retire the remaining output while returning its prepared backing.
    fn drop(&mut self) {
        if !self.reversed {
            self.rows.reverse();
        }
    }
}
/// Owning iterator that releases each decoded row in fetch order and retains backing until drop.
pub struct PreparedSqlQueryRowsIntoIter<A: Send + 'static> {
    /// Fixed native or decoded row backing retained by this query state.
    rows: PreparedSqlQueryRows<A>,
}
impl<A: Send + 'static> IntoIterator for PreparedSqlQueryRows<A> {
    /// Owned row transferred by consumption of the query result.
    type Item = A;
    /// Iterator retaining the prepared result backing until all remaining rows retire.
    type IntoIter = PreparedSqlQueryRowsIntoIter<A>;
    /// Transfer the query rows into their owning iterator.
    fn into_iter(mut self) -> Self::IntoIter {
        self.rows.reverse();
        self.reversed = true;
        PreparedSqlQueryRowsIntoIter { rows: self }
    }
}
impl<A: Send + 'static> Iterator for PreparedSqlQueryRowsIntoIter<A> {
    /// Row removed from the owning iterator.
    type Item = A;
    /// Transfer the next row in the result's logical order.
    fn next(&mut self) -> Option<A> {
        self.rows.rows.pop()
    }
    /// Report the exact number of rows remaining in the owning iterator.
    fn size_hint(&self) -> (usize, Option<usize>) {
        let len = self.rows.rows.len();
        (len, Some(len))
    }
}
impl<A: Send + 'static> ExactSizeIterator for PreparedSqlQueryRowsIntoIter<A> {}

/// Lease acquisition/close belongs only to the independent client runner.
pub enum QueryLease<'a> {
    /// Acquire a session for this runner and close it after query retirement.
    Acquire(
        /// Kernel used to acquire the independently owned session.
        &'a crate::SqlKernel,
    ),
    /// Borrow a session whose transaction and close lifecycle belong to another owner.
    Existing(
        /// Borrowed session governed by its original owner.
        &'a NativeSession,
    ),
}
/// Distinguish a session owned by this query from an externally managed transaction session.
enum RunSession<'a> {
    /// Release the native session as part of this query's settlement.
    Owned(
        /// The native session transferred to the running query.
        NativeSession,
    ),
    /// Use the owning transaction's session for the duration of this query.
    Borrowed(
        /// A borrow preserving ownership in the surrounding transaction.
        &'a NativeSession,
    ),
}
impl Deref for RunSession<'_> {
    /// Native session common to owned and borrowed query paths.
    type Target = NativeSession;

    /// Borrow the underlying session without changing its close authority.
    fn deref(&self) -> &Self::Target {
        match self {
            Self::Owned(session) => session,
            Self::Borrowed(session) => session,
        }
    }
}

/// Stage and decode in one future, retaining the caller's existing work quota.
pub async fn run<A, R, F>(
    lease: QueryLease<'_>,
    factory: F,
    decoder: &RowDecoder<A, R>,
    environment: std::sync::Arc<R>,
    context: effect::NativeContext,
    admission: QueryAdmission<A>,
) -> effect::Exit<PreparedSqlQueryRows<A>, SqlError>
where
    A: Send + 'static,
    R: Send + Sync + 'static,
    F: FnOnce() -> Result<SqlStatement, SqlError> + Send,
{
    let QueryAdmission {
        native,
        output,
        mapper,
        factory_panic,
        work_panic,
        retirement_panic,
        close_panic,
        close_rollback,
        close_settle,
        close_dispose,
        failures,
    } = admission;
    let (mut output, output_limit) = initialize_output(output);
    let cancellation = match context.cancellation() {
        Ok(cancellation) => cancellation,
        Err(error) => return Exit::Fail(SqlError::Memory(error)),
    };
    if cancellation.is_requested() {
        return Exit::Interrupted;
    }
    let session = match lease {
        QueryLease::Acquire(kernel) => match kernel.session().await {
            Ok(session) => RunSession::Owned(session),
            Err(error) => return error.into_exit(),
        },
        QueryLease::Existing(session) => RunSession::Borrowed(session),
    };
    let close = matches!(session, RunSession::Owned(_));
    let statement = if cancellation.is_requested() {
        Err(Exit::Interrupted)
    } else {
        match catch_unwind(AssertUnwindSafe(factory)) {
            Ok(Ok(statement)) => Ok(statement),
            Ok(Err(error)) => Err(error.into_exit()),
            Err(payload) => Err(Exit::Die(factory_panic.capture(payload))),
        }
    };
    let result = AssertUnwindSafe(async {
        let statement = match statement {
            Ok(statement) => statement,
            Err(exit) => return exit,
        };
        if cancellation.is_requested() {
            return Exit::Interrupted;
        }
        // The existing kernel fetch/drain protocol finishes every native result
        // before the first decoder. A failing decoder cannot skip later SQL.
        let native = match stage_native(&session, statement, native)
            .await
            .into_failure()
        {
            Ok(native) => native,
            Err(exit) => return exit,
        };
        decode_staged_rows(
            mapper,
            native,
            (&mut output, output_limit),
            decoder,
            &environment,
            &context,
            cancellation,
        )
        .await
    })
    .catch_unwind()
    .await;
    let outcome = match result {
        Ok(outcome) => outcome,
        Err(payload) => Exit::Die(work_panic.capture(payload)),
    };
    let settlement = settle_query(outcome, output, failures, retirement_panic);
    if !close {
        return settlement.finish();
    }
    let mut rollback = Some(close_rollback);
    let mut settle = Some(close_settle);
    let mut dispose = Some(close_dispose);
    match AssertUnwindSafe(session.close_failures_with_panic(
        &mut rollback,
        &mut settle,
        &mut dispose,
    ))
    .catch_unwind()
    .await
    {
        Ok(Ok(failures)) => append_close_faults(
            settlement,
            [failures.rollback, failures.settle, failures.close],
        )
        .finish(),
        Ok(Err(error)) => settlement
            .append(CleanupFailure::ReleaseFailure(error))
            .finish(),
        Err(payload) => settlement
            .append(CleanupFailure::ReleaseDefect(close_panic.capture(payload)))
            .finish(),
    }
}
/// Retain the output backing and capture its row limit before decoding starts.
fn initialize_output<A: Send + 'static>(
    output: PreparedSqlRowsBuilder<A>,
) -> (PreparedSqlQueryRows<A>, usize) {
    let limit = output.capacity();
    let output = PreparedSqlQueryRows {
        rows: output.finish(),
        reversed: false,
    };
    (output, limit)
}

/// Decode staged rows in order, enforcing cancellation and the admitted output limit before publishing each row.
async fn decode_staged_rows<A, R>(
    mapper: PreparedExitMapper<SqlError>,
    mut native: NativeStage,
    output: (&mut PreparedSqlQueryRows<A>, usize),
    decoder: &RowDecoder<A, R>,
    environment: &std::sync::Arc<R>,
    context: &effect::NativeContext,
    cancellation: &effect::Cancellation,
) -> effect::Exit<(), SqlError>
where
    A: Send + 'static,
    R: Send + Sync + 'static,
{
    use effect::Exit;
    let (output, output_limit) = output;
    if cancellation.is_requested() {
        return Exit::Interrupted;
    }
    if decoder.has_borrowed_decoder_with_env() {
        while let Some(row) = native.pop() {
            if cancellation.is_requested() {
                return Exit::Interrupted;
            }
            if output.rows.len() == output_limit {
                return Exit::Fail(SqlError::RowLimit {
                    limit: output_limit,
                });
            }
            match context.run_sync_exit(|| match decoder.decode_ref_with_env(&row, environment) {
                Ok(value) => Exit::Success(value),
                Err(error) => Exit::Fail(error),
            }) {
                Exit::Success(value) => {
                    if let Err(rejected) = output.rows.try_push(value) {
                        drop(rejected);
                        return Exit::Fail(SqlError::Memory(MemoryError::NoSlot));
                    }
                }
                Exit::Fail(error) => return Exit::Fail(SqlError::Decode(error)),
                Exit::Die(defect) => return Exit::Die(defect),
                Exit::Interrupted => return Exit::Interrupted,
                Exit::FinalizationFailed(details) => {
                    return effect::effect_future! {
                        exit_mapper_map;
                        mapper: mapper,
                        outcome: Exit::<(), _>::FinalizationFailed(details),
                        on_error: SqlError::Decode,
                    };
                }
            }
        }
        return Exit::Success(());
    }
    while let Some(row) = native.pop() {
        if cancellation.is_requested() {
            return Exit::Interrupted;
        }
        if output.rows.len() == output_limit {
            return Exit::Fail(SqlError::RowLimit {
                limit: output_limit,
            });
        }
        match decoder
            .decode(row, environment.clone(), context.clone())
            .await
        {
            Exit::Success(value) => {
                // Capacity was checked before invoking the decoder; this is
                // the same exclusive affine vector throughout execution.
                if let Err(rejected) = output.rows.try_push(value) {
                    drop(rejected);
                    return Exit::Fail(SqlError::Memory(MemoryError::NoSlot));
                }
            }
            Exit::Fail(error) => return Exit::Fail(SqlError::Decode(error)),
            Exit::Die(defect) => return Exit::Die(defect),
            Exit::Interrupted => return Exit::Interrupted,
            Exit::FinalizationFailed(details) => {
                return effect::effect_future! {
                    exit_mapper_map;
                    mapper: mapper,
                    outcome: Exit::<(), _>::FinalizationFailed(details),
                    on_error: SqlError::Decode,
                };
            }
        }
    }
    Exit::Success(())
}

/// Retain successful output or retire partial values before close, keeping the original failure when retirement panics.
fn settle_query<A: Send + 'static>(
    outcome: effect::Exit<(), SqlError>,
    output: PreparedSqlQueryRows<A>,
    failures: CleanupFailures<SqlError>,
    retirement_panic: PreparedPanicReservation,
) -> Settlement<PreparedSqlQueryRows<A>> {
    use effect::CleanupFailure;
    use std::panic::{AssertUnwindSafe, catch_unwind};
    match outcome.into_failure() {
        Ok(()) => Settlement::Success {
            value: output,
            tail: failures,
            retirement: retirement_panic,
        },
        Err(failure) => {
            // Caller values retire before session close; the affine vector
            // drains every row before propagating its first destructor panic.
            let retirement = catch_unwind(AssertUnwindSafe(|| drop(output)))
                .err()
                .map(|payload| CleanupFailure::ReleaseDefect(retirement_panic.capture(payload)));
            let settlement = Settlement::Pending {
                outcome: failure,
                tail: failures,
            };
            match retirement {
                Some(failure) => settlement.append(failure),
                None => settlement,
            }
        }
    }
}

/// Append native rollback, settlement and close faults in their supplied order.
fn append_close_faults<A>(
    mut settlement: Settlement<A>,
    faults: [Option<crate::kernel::CloseFault>; 3],
) -> Settlement<A> {
    use effect::CleanupFailure;
    for fault in faults.into_iter().flatten() {
        let failure = match fault {
            crate::kernel::CloseFault::Sql(error) => CleanupFailure::ReleaseFailure(error),
            crate::kernel::CloseFault::Defect(defect) => CleanupFailure::ReleaseDefect(defect),
        };
        settlement = settlement.append(failure);
    }
    settlement
}

// The carrier is structurally owned until the first cleanup failure. No missing
// reservation branch or fallback can erase the primary outcome.
/// Terminal query outcome and cleanup state carried through ordered retirement and native session close.
enum Settlement<A> {
    /// Decoded output is withheld pending successful close.
    Success {
        /// Successful decoded output withheld until query settlement succeeds.
        value: A,
        /// Additional cleanup failures retained after the first cleanup failure.
        tail: CleanupFailures<SqlError>,
        /// Retirement work retained before publishing the final query result.
        retirement: PreparedPanicReservation,
    },
    /// Execution did not produce an output, but close faults can still be appended.
    Pending {
        /// Primary query outcome retained while later cleanup is appended.
        outcome: effect::Exit<A, SqlError>,
        /// Additional cleanup failures retained after the first cleanup failure.
        tail: CleanupFailures<SqlError>,
    },
    /// Preserve the finalization result once all required cleanup has settled.
    Final(
        /// The combined typed failures or defects from the cleanup operations.
        effect::Finalization<SqlError>,
    ),
}
impl<A> Settlement<A> {
    /// Append a cleanup failure without erasing the primary status or first cleanup fault.
    fn append(self, failure: effect::CleanupFailure<SqlError>) -> Self {
        use effect::{Exit, Finalization, PrimaryOutcome};
        match self {
            Self::Success {
                value,
                tail,
                retirement,
            } => {
                let mut details = Finalization {
                    primary: PrimaryOutcome::Succeeded,
                    first: failure,
                    rest: tail,
                };
                // A failing native close discards an otherwise successful value.
                // Preserve that close failure if its payload destructor also panics.
                if let Err(payload) =
                    std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| drop(value)))
                {
                    details.rest.push(effect::CleanupFailure::ReleaseDefect(
                        retirement.capture(payload),
                    ));
                }
                Self::Final(details)
            }
            Self::Final(mut details) => {
                details.rest.push(failure);
                Self::Final(details)
            }
            Self::Pending {
                outcome: Exit::FinalizationFailed(mut details),
                tail,
            } => {
                drop(tail);
                details.rest.push(failure);
                Self::Final(details)
            }
            Self::Pending { outcome, tail } => {
                let primary = match outcome {
                    Exit::Success(_) => PrimaryOutcome::Succeeded,
                    Exit::Fail(error) => PrimaryOutcome::Failed(error),
                    Exit::Die(defect) => PrimaryOutcome::Defected(defect),
                    Exit::Interrupted => PrimaryOutcome::WasInterrupted,
                    Exit::FinalizationFailed(details) => return Self::Final(details),
                };
                Self::Final(Finalization {
                    primary,
                    first: failure,
                    rest: tail,
                })
            }
        }
    }
    /// Publish the retained outcome after the final close attempt.
    fn finish(self) -> effect::Exit<A, SqlError> {
        match self {
            Self::Success { value, .. } => effect::Exit::Success(value),
            Self::Pending { outcome, .. } => outcome,
            Self::Final(details) => effect::Exit::FinalizationFailed(details),
        }
    }
}
