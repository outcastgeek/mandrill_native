//! Small typed working-set and explicit diagnostic sink for provider fixtures.

use effect::memory::{
    Bytes, FramePool, MemoryError, MemoryPlan, Partition, PreparedMemory, RegionId, SlotLease,
    SlotPool,
};
use effect::prepared_provider::{
    PreparedDiagnosticLease, ProviderBudget, ProviderDiagnostic, ProviderDiagnosticSinkLease,
    ProviderNativeEnvelope, ProviderRefusal, ProviderWorkingSet,
};
use std::alloc::Layout;
use std::sync::{
    Arc,
    atomic::{AtomicUsize, Ordering},
};

/// Named fixture region containing provider work and diagnostic backing.
pub const REGION: RegionId = RegionId::named("provider-fixture");
/// Explicit native-worker envelope declared by these scalar provider fixtures.
pub const NATIVE: ProviderNativeEnvelope = ProviderNativeEnvelope {
    workers: 1,
    stack_bytes: 1024 * 1024,
    contract: "one native worker, one prepared entry, existing borrowed runtime reactor",
};

/// Prepare the fixture provider region using the default plan preparation entry point.
#[allow(clippy::redundant_closure_for_method_calls)]
pub fn memory() -> Result<PreparedMemory<'static>, MemoryError> {
    memory_with(|plan| plan.prepare())
}

/// Build the fixture memory plan and let the consumer choose its preparation backing.
pub fn memory_with(
    prepare: impl FnOnce(MemoryPlan<'_>) -> Result<PreparedMemory<'static>, MemoryError>,
) -> Result<PreparedMemory<'static>, MemoryError> {
    let bytes = Bytes::new(2 * 1024 * 1024);
    let partitions = [Partition {
        id: REGION,
        capacity: bytes,
    }];
    prepare(MemoryPlan::new(bytes, &partitions)?.metadata(REGION)?)
}

/// Working-set witness for inline scalar callbacks using the preconfigured native runtime.
pub struct ScalarWork;

// SAFETY: fixture callbacks capture fixed inline scalars or share their already
// created runtime. Output is an inline scalar. Worker wake controls are
// prepared by the backend, and the caller owns the selected native reactor.
unsafe impl ProviderWorkingSet for ScalarWork {
    /// Declares bounded scalar work and reliance on the caller's prepared runtime.
    const CONTRACT: &'static str = "inline test values and preconfigured native runtime";
}

/// A checked-out regional diagnostic record paired with the delivery counter.
struct DiagnosticSink {
    /// Record leased before the provider emits an event.
    record: SlotLease<'static, Option<ProviderDiagnostic>>,
    /// Shared counter incremented after an event is stored.
    delivered: Arc<AtomicUsize>,
}

// SAFETY: This sink checks out a concrete regional record for each event
// before testing work. It consumes the event immediately and counts each
// delivery. Test payloads are ordinary provider scalars/static panic text.
unsafe impl ProviderDiagnosticSinkLease for DiagnosticSink {
    /// Declares that delivery consumes an already reserved record immediately.
    const CONTRACT: &'static str = "preallocated fixture record with immediate counted receipt";

    /// Stores and counts the diagnostic, then releases its payload before returning.
    fn deliver(mut self, event: ProviderDiagnostic) {
        *self.record = Some(event);
        self.delivered.fetch_add(1, Ordering::Relaxed);
        drop(self.record.take());
    }
}

/// Prepared diagnostic records and frames with an immediate counted-delivery sink.
pub struct Diagnostics {
    /// Pool from which each pending diagnostic leases a record.
    records: SlotPool<'static, Option<ProviderDiagnostic>>,
    /// Frames that own the concrete diagnostic sink leases.
    frames: FramePool<'static>,
    /// Shared count of provider events that reached a sink.
    delivered: Arc<AtomicUsize>,
}

impl Diagnostics {
    /// Provision diagnostic slots and sink frames before provider work begins.
    pub fn prepare(memory: &PreparedMemory<'static>) -> Result<Self, MemoryError> {
        Ok(Self {
            records: memory.slots(REGION, 3, |_| Ok(None))?,
            frames: memory.frames(REGION, 3, Layout::new::<DiagnosticSink>())?,
            delivered: Arc::new(AtomicUsize::new(0)),
        })
    }

    /// Reserves both the sink frame and its record before constructing a lease.
    fn reserve(&self) -> Result<PreparedDiagnosticLease, ProviderRefusal> {
        let frame = self.frames.reserve()?;
        let record = self.records.try_checkout()?;
        PreparedDiagnosticLease::new(
            frame,
            DiagnosticSink {
                record,
                delivered: Arc::clone(&self.delivered),
            },
        )
    }

    /// Reserve independent notification, worker-retirement, and execution-retirement diagnostic sinks.
    pub fn budget<D: ProviderWorkingSet>(
        &self,
        working_set: D,
    ) -> Result<ProviderBudget<D>, ProviderRefusal> {
        Ok(ProviderBudget {
            working_set,
            notification: self.reserve()?,
            worker_retirement: self.reserve()?,
            execution_retirement: self.reserve()?,
        })
    }

    /// Read the number of diagnostic events delivered to the fixture sink.
    pub fn deliveries(&self) -> usize {
        self.delivered.load(Ordering::Relaxed)
    }
}
