//! A concrete generated native run with counted reusable root/output records.
//! Consumer ownership survives rendering and native stdout delivery. This is not
//! a claim of full Effect-graph/all13/foreign-allocation or 512MiB qualification.
use effect::memory::{
    Bytes, FramePool, Memory, MemoryConfiguration, MemoryError, MemoryPolicy, Partition,
    PreparedMemory, ProgramAllocator, RegionId, SlotPool, StaticBootstrap, Text, TextLease,
};
use effect::{
    DynamicRunContract, Exit, LeasedRunResult, PreparedInvocation, PreparedNativeReservation,
    PreparedOutput, PreparedRunContext, PreparedRunDemand, effect_prepare, memory, memory_write,
};
use std::io::Write;
use std::sync::Arc;

// The complete allocator-controlled program budget is fixed before main. The
// bootstrap's storage AND bookkeeping and global adapter are charged in full;
// the remainder holds R's control records, payloads and residual process heap.
const PROGRAM_BYTES: usize = 2 * 1024 * 1024;
const BOOTSTRAP_BYTES: usize = 256 * 1024;
const BACKING_BYTES: usize = PROGRAM_BYTES
    - std::mem::size_of::<StaticBootstrap<BOOTSTRAP_BYTES>>()
    - std::mem::size_of::<ProgramAllocator>();
static BOOTSTRAP: StaticBootstrap<BOOTSTRAP_BYTES> = StaticBootstrap::new();
#[global_allocator]
static GLOBAL: ProgramAllocator = ProgramAllocator::with_bootstrap(&BOOTSTRAP);
static mut BACKING: [std::mem::MaybeUninit<u8>; BACKING_BYTES] =
    [std::mem::MaybeUninit::uninit(); BACKING_BYTES];
const METADATA: RegionId = RegionId::named("metadata");
const RECEIPTS: RegionId = RegionId::named("receipts");
const PROCESS: RegionId = RegionId::named("process");
struct PriceMenu {
    unit_cents: usize,
}
struct LineItem {
    quantity: usize,
    unit_cents: usize,
}
struct PricingServices {
    quantity: effect::PreparedGraphResourceValue<usize>,
    menu: effect::PreparedGraphResourceValue<PriceMenu>,
}
type PriceValue = Result<usize, effect::Defect>;
type Price = LeasedRunResult<Result<usize, ReceiptError>, PriceValue, !>;
struct Cafe {
    memory: Memory<'static>,
    receipts: SlotPool<'static, Text<'static>>,
    price: Price,
}
memory! { capability Cafe => self.memory; }
#[derive(Debug)]
enum ReceiptError {
    Capacity,
    Io(std::io::Error),
    Outcome,
}
impl std::fmt::Display for ReceiptError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Capacity => f.write_str("receipt capacity exceeded"),
            Self::Io(error) => error.fmt(f),
            Self::Outcome => f.write_str("receipt interrupted or finalization failed"),
        }
    }
}
impl std::error::Error for ReceiptError {}
fn setup<T>(
    stage: &str,
    memory: &PreparedMemory<'_>,
    result: Result<T, MemoryError>,
) -> Result<T, MemoryError> {
    result.inspect_err(|error| {
        let _ = writeln!(
            std::io::stderr().lock(),
            "receipt setup {stage}: {error}; receipts {:?}; metadata {:?}",
            memory.usage(RECEIPTS),
            memory.usage(METADATA),
        );
    })
}
#[derive(Clone, Copy)]
struct PricingDemand {
    frames_per_run: usize,
    frame_layout: std::alloc::Layout,
    cleanup_sites: usize,
}
struct PreparedPools {
    prepared: PreparedMemory<'static>,
    receipts: SlotPool<'static, Text<'static>>,
    frames: FramePool<'static>,
    price_frames: FramePool<'static>,
    cleanup: effect::PreparedCleanupConfig<!>,
}
fn prepare_backing_memory(
    capacity: usize,
    demand: &PreparedRunDemand,
    price_demand: &PricingDemand,
) -> Result<PreparedMemory<'static>, MemoryError> {
    let receipt_frame_count = demand
        .frames_per_run
        .checked_mul(capacity)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    // Count actual pool/control layouts and every separately allocated payload.
    let allocations = capacity
        .checked_add(receipt_frame_count)
        .and_then(|count| count.checked_add(price_demand.frames_per_run))
        .and_then(|count| {
            price_demand
                .cleanup_sites
                .checked_mul(2)
                .and_then(|cleanup| count.checked_add(cleanup))
        })
        .and_then(|count| count.checked_add(5))
        .ok_or(MemoryError::ArithmeticOverflow)?;
    // Region headers use three words and free blocks use two. This conservative
    // reserve also covers 64-byte alignment, rounding and unusable trailing bytes.
    let allocation_overhead = 8 * std::mem::size_of::<usize>() + 2 * 64;
    let receipt_bytes = SlotPool::<Text<'static>>::storage_bytes(capacity)?
        .checked_add(Bytes::new(1024).checked_mul(capacity)?)?
        .checked_add(FramePool::storage_bytes(
            receipt_frame_count,
            demand.frame_layout,
        )?)?
        .checked_add(FramePool::storage_bytes(
            price_demand.frames_per_run,
            price_demand.frame_layout,
        )?)?
        .checked_add(effect::PreparedCleanupPool::<!>::storage_bytes(
            price_demand.cleanup_sites,
            4,
        )?)?
        .checked_add(FramePool::storage_bytes(
            price_demand.cleanup_sites,
            effect::PreparedCleanupPool::<!>::frame_layout(),
        )?)?
        .checked_add(Bytes::new(allocation_overhead).checked_mul(allocations)?)?
        .checked_add(Bytes::new(64))?;
    let remaining = BACKING_BYTES
        .checked_sub(64 * 1024)
        .and_then(|bytes| bytes.checked_sub(receipt_bytes.get()))
        .ok_or(MemoryError::BudgetExceeded {
            required: receipt_bytes,
            available: Bytes::new(BACKING_BYTES - 64 * 1024),
        })?;
    // The process partition receives the remaining fixed budget. Its observed
    // high-water mark is reported below; no unmeasured 1 MiB minimum is imposed.
    // These capacities are example configuration, pending workload measurement.
    // BoundedAllocation keeps the process partition usable after R is sealed.
    let configuration = MemoryConfiguration::new(
        Bytes::new(BACKING_BYTES),
        [
            Partition {
                id: METADATA,
                capacity: Bytes::new(64 * 1024),
            },
            Partition {
                id: RECEIPTS,
                capacity: receipt_bytes,
            },
            Partition {
                id: PROCESS,
                capacity: Bytes::new(remaining),
            },
        ],
    )?
    .policy(MemoryPolicy::BoundedAllocation)
    .metadata(METADATA)?
    .alignment(64)?;
    // SAFETY: main executes once; no other code accesses BACKING. Its static
    // bytes remain exclusive to this memory owner and its derived capabilities
    // for the process lifetime, including late global frees after main returns.
    let backing = unsafe {
        std::slice::from_raw_parts_mut(
            std::ptr::addr_of_mut!(BACKING).cast::<std::mem::MaybeUninit<u8>>(),
            BACKING_BYTES,
        )
    };
    configuration.prepare_borrowed(backing)
}
fn prepare_pools(
    capacity: usize,
    demand: &PreparedRunDemand,
    price_demand: &PricingDemand,
) -> Result<PreparedPools, MemoryError> {
    let prepared = prepare_backing_memory(capacity, demand, price_demand)?;
    let payload = RECEIPTS;
    let receipts = setup(
        "texts",
        &prepared,
        prepared.texts(payload, capacity, 1024.into()),
    )?;
    let frames = setup(
        "receipt frames",
        &prepared,
        prepared.frames(
            payload,
            demand
                .frames_per_run
                .checked_mul(capacity)
                .ok_or(MemoryError::ArithmeticOverflow)?,
            demand.frame_layout,
        ),
    )?;
    let price_frames = setup(
        "price frames",
        &prepared,
        prepared.frames(
            payload,
            price_demand.frames_per_run,
            price_demand.frame_layout,
        ),
    )?;
    // This example selects four retained secondary entries per aggregation site;
    // the pool reserves one additional overflow marker in each buffer.
    let cleanup_pool = setup(
        "cleanup pool",
        &prepared,
        effect::PreparedCleanupPool::<!>::prepare(
            &prepared,
            payload,
            price_demand.cleanup_sites,
            4,
        ),
    )?;
    let cleanup_frames = setup(
        "cleanup frames",
        &prepared,
        prepared.frames(
            payload,
            price_demand.cleanup_sites,
            effect::PreparedCleanupPool::<!>::frame_layout(),
        ),
    )?;
    let cleanup = effect::PreparedCleanupConfig::new(cleanup_pool, cleanup_frames);
    Ok(PreparedPools {
        prepared,
        receipts,
        frames,
        price_frames,
        cleanup,
    })
}
fn extract_price(priced: PreparedInvocation<PriceValue, !>) -> Result<Price, std::io::Error> {
    futures_executor::block_on(effect_prepare! { run; invocation: priced, })
        .map(|outcome: &Exit<PriceValue, !>| match outcome {
            Exit::Success(Ok(cents)) => Ok(*cents),
            Exit::Success(Err(_))
            | Exit::Fail(_)
            | Exit::Die(_)
            | Exit::Interrupted
            | Exit::FinalizationFailed(_) => Err(ReceiptError::Outcome),
        })
        .map_err(|_| std::io::Error::other("price output is still shared"))
}
fn deliver_and_report(
    output: PreparedOutput<TextLease<'static>, ReceiptError>,
    owner: &Cafe,
    close: impl FnOnce(),
) -> Result<(), Box<dyn std::error::Error>> {
    // SAFETY: the original receipt/error moves only into this Future. It is
    // neither sent nor stored elsewhere; write/flush settle synchronously and
    // the captured outcome is destroyed before the consumer's origin lease.
    let consumer = unsafe {
        output.map_owned_unchecked(|outcome| async move {
            match outcome {
                Exit::Success(receipt) => {
                    let delivered = std::io::stdout()
                        .lock()
                        .write_all(receipt.as_str().as_bytes())
                        .and_then(|()| std::io::stdout().lock().flush())
                        .map_err(ReceiptError::Io);
                    drop(receipt);
                    delivered
                }
                Exit::Fail(error) => Err(error),
                Exit::Die(_) | Exit::Interrupted | Exit::FinalizationFailed(_) => {
                    Err(ReceiptError::Outcome)
                }
            }
        })
    }
    .map_err(|_| std::io::Error::other("receipt output is still shared"))?;
    // Ready-output transfer ownership is acquired BEFORE this consumer is polled.
    let consumer = consumer
        .prepare_future()
        .map_err(|(error, _consumer)| error)?;
    let delivered = futures_executor::block_on(consumer);
    close();
    writeln!(
        std::io::stderr().lock(),
        "program memory: receipts {:?}; process {:?}; global {:?}",
        owner.memory.usage(RECEIPTS),
        owner.memory.usage(PROCESS),
        GLOBAL.usage(),
    )?;
    match &*delivered {
        Ok(()) => Ok(()),
        Err(error) => Err(std::io::Error::other(error.to_string()).into()),
    }
}
fn main() -> Result<(), Box<dyn std::error::Error>> {
    let pricing = effect_prepare! {
        graph;
        program: effect::effect_with_layer! {
            layer: effect::layer! {
                provide;
                left: effect::layer! {
                    merge;
                    left: effect::layer! { build |_scope| { PriceMenu { unit_cents: 475 } }, },
                    right: effect::layer! { build |_scope| { 2_usize }, },
                    combine |menu: PriceMenu, quantity: usize| { LineItem { quantity,unit_cents: menu.unit_cents } },
                },
                right: effect::layer! {
                    construction: (effect::effect_scope_acquire! { construction; },effect::effect_scope_acquire! { construction; }),
                    build |_scope: effect::PreparedScope<!>,(quantity_permit,menu_permit)| {
                        let quantity=effect::effect_scope_acquire! {
                            permit: quantity_permit,
                            acquire: effect::service! { env |line: &LineItem| { line.quantity } },
                            release |_quantity| {},
                        }?;
                        let menu=effect::effect_scope_acquire! {
                            permit: menu_permit,
                            acquire: effect::service! { env |line: &LineItem| { PriceMenu { unit_cents: line.unit_cents } } },
                            release |_menu| {},
                        }?;
                        PricingServices { quantity,menu }
                    },
                },
            },
            body {
                let total = effect::service! { env |services: &PricingServices| { services.quantity.with(|quantity| services.menu.with(|menu| quantity * menu.unit_cents)).and_then(core::convert::identity) } }?;
                total
            },
        },
        contract: DynamicRunContract::GeneratedGraph { clock_ticks: 0, contexts: 2, listeners: 0, bridges: 0 },
    };
    let raw_price_demand = pricing.demand(1)?;
    let price_demand = PricingDemand {
        frames_per_run: raw_price_demand.frames_per_run,
        frame_layout: raw_price_demand.frame_layout,
        cleanup_sites: raw_price_demand.cleanup_sites,
    };
    let plan = effect_prepare! {
        plan;
        body: |environment: Arc<Cafe>, context: PreparedRunContext<TextLease<'static>,ReceiptError>, (mut receipt,reservation): (TextLease<'static>,PreparedNativeReservation<TextLease<'static>,ReceiptError>)| async move {
            if context.is_cancelled() { return Exit::Interrupted; }
            let total = match &*environment.price { Ok(total) => *total,Err(_) => return Exit::Fail(ReceiptError::Outcome) };
            let format = effect_prepare! {
                native_reserved; reservation: reservation, body: move |_child| async move {
                receipt.clear();
                if memory_write! { into: receipt, format: format_args!("Cafe receipt\n2 oat lattes\nTotal: {}.{:02}\n",total / 100,total % 100), }.is_err() {
                    return Exit::Fail(ReceiptError::Capacity);
                }
                Exit::Success(receipt)
            }, };
            format.await
        },
        reserve: |environment: &Arc<Cafe>, context| {
            let receipt = environment.receipts.try_checkout()?;
            let child = context.child()?;
            let reservation = effect_prepare! { reserve_native; context: child, }.map_err(|(error,_child)|error)?;
            Ok((receipt,reservation))
        },
        contract: DynamicRunContract::ConcreteFuture { clock_ticks: 0, contexts: 3, listeners: 2, bridges: 0 },
    };
    let capacity = 2_usize;
    let demand = plan.demand(capacity)?;
    let PreparedPools {
        prepared,
        receipts,
        frames,
        price_frames,
        cleanup,
    } = prepare_pools(capacity, &demand, &price_demand)?;
    let pricing = pricing.with_cleanup(cleanup);
    let pricing = effect_prepare! { prepare; plan: pricing, memory: prepared, region: METADATA, capacity: 1, frames: price_frames, }?;
    let run = effect_prepare! { prepare; plan: plan, memory: prepared, region: METADATA, capacity: capacity, frames: frames, }?;
    let priced = effect_prepare! { admit; run: &pricing, environment: Arc::new(()), }?;
    let price = extract_price(priced)?;
    let memory = prepared.seal();
    // Prior startup allocations retain bootstrap provenance. Activation retains
    // the same static backing as R and never falls back to bootstrap or System.
    GLOBAL.activate(&memory, PROCESS)?;
    let environment = Arc::new(Cafe {
        memory,
        receipts,
        price,
    });
    // Keep the actual pricing-output owner through rendering AND delivery,
    // including consumer Future destruction and Ready-output inspection.
    let pricing_delivery_owner = Arc::clone(&environment);
    let invocation = effect_prepare! { admit; run: &run, environment: environment, }?;
    let output = futures_executor::block_on(effect_prepare! { run; invocation: invocation, });
    deliver_and_report(output, &pricing_delivery_owner, || run.close())
}
