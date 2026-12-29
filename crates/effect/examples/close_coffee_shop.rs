//! Sam inspects recorded pickup cups and files the scheduled closing checklist.
//!
//! Run: `cargo +1.100.0 run -p effect --example close_coffee_shop`.
//! An `OrderPad` is café state. Effect owns activation-scoped resources, addressed
//! dispatch, leased closing responsibility, and calendar planning. The local store
//! demonstrates ownership within this process; it is not a distributed deployment.
//! Input: ticket 104 has two cups waiting. Expected: inspection and a 17:00 UTC
//! checklist recording those same two cups. The supplied wall clock is advanced
//! to that recorded closing instant; this does not lock a physical café.

#[path = "support/program_memory.rs"]
mod program_memory;

use effect::{
    effect_die, effect_fail, effect_from_result, effect_map_error, effect_provide_some,
    effect_resource, effect_sync,
};
pub mod cafe_support;
use cafe_support::transport::request;
use cafe_support::{Cafe, key, limits, parse_policy, rpc_policy};
use effect::cluster::{
    ActivationId, ActivationOutcome, ClusterActivationStore, ClusterAddress, ClusterDefinition,
    ClusterEntityId, ClusterEntityType, ClusterOwner, ClusterScheduleError, ClusterScheduleId,
    ClusterShardId, ClusterStoreError, ConcurrentOccurrencePolicy, EntityActivationError,
    EntityResourcePlan, SingletonError, SingletonOutcome,
};
use effect::rpc::{OperationId, RpcVersion};
use effect::{
    CalendarTimeError, CalendarTransitionPolicy, Cron, CronSearchBudget, DayMatch, Effect, Exit,
    FixedOffsetZone, GapPolicy, JsonValue, MissedOccurrencePolicy, OverlapPolicy, PureCodec,
    ResourceValue, Scope, UtcMillis, cluster, cluster_schedule, effect, effect_scope, entity,
    entity_resource, json_i64, json_string, rpc_operation, schema, schema_enum, service, singleton,
};
use std::convert::Infallible;
use std::io::Write;
use std::num::{NonZeroU32, NonZeroUsize};
use std::sync::Arc;
use std::time::Duration;

/// A barista's pickup pad is acquired for one ticket's active ownership.
pub struct OrderPad {
    /// Printed order number.
    number: String,
    /// Pickup name.
    customer: String,
    /// Completed cups waiting for pickup.
    cups: i64,
}
/// Customer status returned by the addressed pickup counter.
#[derive(Debug)]
pub struct OrderStatus {
    /// Customer whose drinks are ready.
    customer: String,
    /// Ready cup count.
    cups: i64,
}
/// Daily staff result after the final counter inspection.
#[derive(Debug)]
pub struct ClosingSummary {
    /// Staff member responsible for locking the counter.
    barista: String,
    /// Cups left for collection before locking up.
    waiting_cups: i64,
}
/// Domain feedback stays distinct from resource and ownership errors.
#[derive(Debug)]
pub enum CounterProblem {
    /// A request was sent to a different ticket's pickup pad.
    UnknownTicket,
}
/// Acquisition failures can include a nested activation error without losing its cause.
type PadActivationError = EntityActivationError<ClosingProblem, ClusterStoreError, Infallible>;
/// Staff recipe retains store, acquisition, dispatch, calendar, and singleton details.
#[derive(Debug)]
pub enum ClosingProblem {
    /// Caller-funded execution or a native request buffer refused admission.
    Memory(effect::memory::MemoryError),
    /// The ownership store failed.
    Store(ClusterStoreError),
    /// Another barista currently owns the ticket.
    Busy,
    /// Acquiring the ticket's resources failed.
    Pad(Box<PadActivationError>),
    /// Checked addressed dispatch failed.
    Pickup(EntityActivationError<Infallible, ClusterStoreError, Infallible>),
    /// Closing ownership or the body failed.
    Closing(SingletonError<CounterProblem, ClusterStoreError, Infallible>),
    /// The bounded closing calendar could not be planned.
    Calendar(ClusterScheduleError<CalendarTimeError>),
}
/// This shift uses local café state acquired per ticket rather than a global business service.
type CoffeeShop = Cafe<OrderPad>;
/// Typed pickup response, separate from runtime ownership metadata.
fn status_schema() -> Result<PureCodec<OrderStatus, JsonValue>, effect::Defect> {
    schema! { struct OrderStatus { customer: json_string(), cups: json_i64() } policy: parse_policy() }.map_err(|error| effect::Defect::new(format!("pickup status: {error:?}")))
}
/// Customer error codec preserves the ticket mismatch as business feedback.
fn problem_schema() -> Result<PureCodec<CounterProblem, JsonValue>, effect::Defect> {
    schema_enum! {
        enum CounterProblem { UnknownTicket => "unknown-ticket" }
        tag_field: "problem", content_field: "details", policy: parse_policy()
    }
    .map_err(|error| effect::Defect::new(format!("counter problem: {error:?}")))
}
/// Reusable activation resource helper opens and releases the barista's ticket pad.
fn pickup_pad() -> EntityResourcePlan<ResourceValue<Arc<OrderPad>>, ClosingProblem, CoffeeShop> {
    entity_resource! {
        acquire |_activation| {
            let pad = service! { env: |cafe: &CoffeeShop| cafe.services.clone(), }?;
            let written = writeln!(std::io::stdout().lock(), "Sam opens the recorded pickup pad for ticket {}.", pad.number);
            match written { Ok(()) => (), Err(error) => effect_die! { defect: effect::Defect::from_io(error), }?, }
            effect_resource! {
                binding; acquire: effect_sync! { once; body: move || pad, }, release: |_, _| effect_resource! {
                    release_effect; program: effect! {
                        let written = writeln!(std::io::stdout().lock(), "Sam puts away the recorded pickup pad.");
                        match written { Ok(()) => (), Err(error) => effect_die! { defect: effect::Defect::from_io(error), }?, }
                    },
                },
            }?
        },
    }
}
/// The addressed handler reads its acquired pad and accepts only that ticket number.
fn pickup_status(
    pad: Arc<ResourceValue<Arc<OrderPad>>>,
    number: String,
) -> Effect<OrderStatus, CounterProblem, CoffeeShop> {
    effect! {
        let pad = pad.clone(); let number = number.clone();
        let status = match pad.with(move |pad| {
            if pad.number == number { Ok(OrderStatus { customer: pad.customer.clone(), cups: pad.cups }) }
            else { Err(CounterProblem::UnknownTicket) }
        }) {
            Ok(status) => status,
            Err(defect) => effect_die! { defect: defect, }?,
        };
        let status = effect_from_result! { once; result: status, }?;
        let written = writeln!(std::io::stdout().lock(), "Pickup pad: {} has {} cups ready.", status.customer, status.cups);
        match written { Ok(()) => (), Err(error) => effect_die! { defect: effect::Defect::from_io(error), }?, }
        status
    }
}
struct CounterPad(Arc<OrderPad>);

fn counter_cups(
    pad: Arc<CounterPad>,
    _request: String,
) -> Effect<i64, CounterProblem, CoffeeShop> {
    let output = effect::effect_sync! {
        once; body: move || {
        match writeln!(std::io::stdout().lock(), "Counter inspection: {} cups await {}.", pad.0.cups, pad.0.customer) {
            Ok(()) => Exit::Success(pad.0.cups),
            Err(error) => Exit::Die(effect::Defect::from_io(error)),
        }
    }, };
    effect! { bind; program: output, body: |outcome| effect! { from_exit_once; exit: outcome, }, }
}

fn counter_notice(
    pad: Arc<CounterPad>,
    barista: String,
) -> Effect<String, CounterProblem, CoffeeShop> {
    let output = effect::effect_sync! {
        once; body: move || {
        let notice = format!("{barista}: ticket {} is awaiting pickup before the 17:00 UTC closing check", pad.0.number);
        match writeln!(std::io::stdout().lock(), "Counter notice: {notice}.") {
            Ok(()) => Exit::Success(notice),
            Err(error) => Exit::Die(effect::Defect::from_io(error)),
        }
    }, };
    effect! { bind; program: output, body: |outcome| effect! { from_exit_once; exit: outcome, }, }
}

/// One order activation owns the pad until every addressed request in this scope finishes.
type ClosingExecution = program_memory::ScopedExecution<CoffeeShop, ClosingProblem>;
type Requests = effect::memory::SlotPool<'static, effect::memory::Buffer<'static>>;

fn dispatch_pickup_request(
    buffers: Arc<Requests>,
    request: Vec<u8>,
    entity: effect::cluster::ActivatedEntity<CoffeeShop>,
    address: ClusterAddress,
) -> Effect<(), ClosingProblem, CoffeeShop> {
    let request = effect::effect_try_sync! {
        once;
        body: move || -> Result<effect::memory::BufferView<'static>, effect::memory::MemoryError> {
            let mut lease = buffers.try_checkout()?;
            lease.extend_from_slice(&request)?;
            Ok(effect::memory::BufferView::new(lease.share()))
        },
        on_error: ClosingProblem::Memory,
    };
    effect! {
        bind; program: request, body: move |request: effect::memory::BufferView<'static>| {
            effect_map_error! {
                program: effect::effect_map! { program: entity.execute(address.clone(), request), map: |_| (), },
                map: ClosingProblem::Pickup,
            }
        },
    }
}

struct ClosingCatalog {
    catalog: ClusterDefinition<ClosingProblem, CoffeeShop>,
    counter_address: ClusterAddress,
    counter_request: Vec<u8>,
    notice_request: Vec<u8>,
    ticket_address: ClusterAddress,
    wire_request: Vec<u8>,
    inspection_activation: ActivationId,
    order_activation: ActivationId,
}

fn build_closing_catalog() -> Result<ClosingCatalog, effect::Defect> {
    let ticket_type = ClusterEntityType::new("coffee-pickup-ticket")
        .map_err(|error| effect::Defect::new(format!("ticket type: {error:?}")))?;
    let pickup_operation_id = OperationId::new("pickup-status")
        .map_err(|error| effect::Defect::new(format!("operation: {error:?}")))?;
    let pickup_status_codec = status_schema()?;
    let problem = problem_schema()?;
    let status = rpc_operation! {
        id: pickup_operation_id, version: RpcVersion::new(NonZeroU32::MIN),
        request: json_string(), success: pickup_status_codec, error: problem.clone(), limits: limits(),
    };
    let wire_request = request(&status, "maya-pickup", &String::from("104"))?;
    let pad = entity! { entity_type: ticket_type.clone(), resources: pickup_pad(), handlers: [status => pickup_status] };
    let counter_type = ClusterEntityType::new("coffee-counter")
        .map_err(|error| effect::Defect::new(format!("counter type: {error:?}")))?;
    let cups_operation_id = OperationId::new("waiting-cups")
        .map_err(|error| effect::Defect::new(format!("operation: {error:?}")))?;
    let cups = rpc_operation! {
        id: cups_operation_id, version: RpcVersion::new(NonZeroU32::MIN),
        request: json_string(), success: json_i64(), error: problem.clone(), limits: limits(),
    };
    let counter_request = request(&cups, "sam-inspection", &String::from("Sam"))?;
    let notice_operation_id = OperationId::new("counter-notice")
        .map_err(|error| effect::Defect::new(format!("operation: {error:?}")))?;
    let notice = rpc_operation! {
        id: notice_operation_id, version: RpcVersion::new(NonZeroU32::MIN),
        request: json_string(), success: json_string(), error: problem, limits: limits(),
    };
    let notice_request = request(&notice, "sam-closing-notice", &String::from("Sam"))?;
    let counter = entity! {
        entity_type: counter_type.clone(),
        resources: entity_resource! { service! { env: |cafe: &CoffeeShop| CounterPad(Arc::clone(&cafe.services)), }? },
        handlers: [
            cups => counter_cups,
            notice => counter_notice,
        ],
    };
    let counter_address = ClusterAddress {
        entity_type: counter_type,
        entity: ClusterEntityId::from_stable(key("front-counter")?),
        shard: ClusterShardId::from_stable(key("cafe")?),
    };
    let catalog: ClusterDefinition<ClosingProblem, CoffeeShop> =
        cluster! { policy: rpc_policy(), entities: [pad, counter] }
            .map_err(|error| effect::Defect::new(format!("café catalog: {error:?}")))?;
    let ticket_address = ClusterAddress {
        entity_type: ticket_type,
        entity: ClusterEntityId::from_stable(key("order-104")?),
        shard: ClusterShardId::from_stable(key("cafe")?),
    };
    let inspection_activation = ActivationId::from_stable(key("sam-counter-inspection")?);
    let order_activation = ActivationId::from_stable(key("sam-order-104")?);
    Ok(ClosingCatalog {
        catalog,
        counter_address,
        counter_request,
        notice_request,
        ticket_address,
        wire_request,
        inspection_activation,
        order_activation,
    })
}

fn check_pickup_pad(
    control: &Arc<ClosingExecution>,
    buffers: Arc<Requests>,
) -> Effect<(), ClosingProblem, CoffeeShop> {
    let scope_control = Arc::clone(control);
    effect_scope! {
        storage: &control.storage, execution: &control.execution,
        body: move |scope: Scope<ClosingProblem>| {
            let buffers = Arc::clone(&buffers);
            let shared_scope = Arc::new(scope);
            let scope_control = Arc::clone(&scope_control);
            effect! {
                storage: &scope_control.storage;
                scopes: &scope_control.scopes;
                let buffers = Arc::clone(&buffers);
                let shared_scope = Arc::clone(&shared_scope);
                let setup = match build_closing_catalog() {
                    Ok(setup) => setup,
                    Err(error) => effect_die! { defect: error, }?,
                };
                let store = service! { env: |cafe: &CoffeeShop| cafe.activation.clone(), }?;
                let counter_ownership = effect_map_error! {
                    program: effect_provide_some! {
                        program: store.activate(setup.counter_address.clone(), setup.inspection_activation, UtcMillis::new(0), UtcMillis::new(100)),
                        project: |_: &CoffeeShop| (),
                    },
                    map: ClosingProblem::Store,
                }?;
                let counter_owner = match counter_ownership {
                    ActivationOutcome::Activated { lease, .. } => lease.owner,
                    ActivationOutcome::AlreadyActive(_) | ActivationOutcome::Busy(_) => effect_fail! { error: ClosingProblem::Busy, }?,
                };
                let counter_scope = match shared_scope.try_clone() {
                    Ok(scope) => scope,
                    Err(error) => {
                        effect_die! {
                            defect: effect::Defect::new(format!("clone counter activation scope: {error:?}")),
                        }?
                    }
                };
                let live_counter = effect_map_error! {
                    program: setup.catalog.activate(counter_scope, counter_owner),
                    map: |problem| ClosingProblem::Pad(Box::new(problem)),
                }?;
                dispatch_pickup_request(Arc::clone(&buffers), setup.counter_request, live_counter.clone(), setup.counter_address.clone())?;
                dispatch_pickup_request(Arc::clone(&buffers), setup.notice_request, live_counter, setup.counter_address)?;
                let ownership = effect_map_error! {
                    program: effect_provide_some! {
                        program: store.activate(setup.ticket_address.clone(), setup.order_activation, UtcMillis::new(0), UtcMillis::new(100)),
                        project: |_: &CoffeeShop| (),
                    },
                    map: ClosingProblem::Store,
                }?;
                let owner = match ownership {
                    ActivationOutcome::Activated { lease, .. } => lease.owner,
                    ActivationOutcome::AlreadyActive(_) | ActivationOutcome::Busy(_) => effect_fail! { error: ClosingProblem::Busy, }?,
                };
                let order_scope = match shared_scope.try_clone() {
                    Ok(scope) => scope,
                    Err(error) => {
                        effect_die! {
                            defect: effect::Defect::new(format!("clone order activation scope: {error:?}")),
                        }?
                    }
                };
                let live = effect_map_error! {
                    program: setup.catalog.activate(order_scope, owner),
                    map: |problem| ClosingProblem::Pad(Box::new(problem)),
                }?;
                dispatch_pickup_request(buffers, setup.wire_request, live, setup.ticket_address)?;
            }
        },
    }
}
/// Plan the daily 17:00 UTC closing occurrence, then assign its work to one leased barista.
fn closing_shift(
    control: &Arc<ClosingExecution>,
    buffers: Arc<Requests>,
) -> Effect<(), ClosingProblem, CoffeeShop> {
    let run_control = Arc::clone(control);
    effect! {
        storage: &control.storage;
        scopes: &control.scopes;
        let control = Arc::clone(&run_control);
        let buffers = Arc::clone(&buffers);
        check_pickup_pad(&control, buffers)?;
        let closing_time = UtcMillis::new(17 * 60 * 60 * 1000);
        service! { env: move |cafe: &CoffeeShop| cafe.wall.set(closing_time), }?;
        let closing_schedule_key = match key("daily-counter-close") { Ok(value) => value, Err(error) => effect_die! { defect: error, }?, };
        let closing_calendar = match Cron::parse("0 0 17 * * *", DayMatch::Both) { Ok(value) => value, Err(error) => effect_die! { defect: effect::Defect::new(format!("daily closing time: {error:?}")), }?, };
        let schedule = cluster_schedule! {
            id: ClusterScheduleId::from_stable(closing_schedule_key),
            cron: closing_calendar,
            transitions: CalendarTransitionPolicy { gap: GapPolicy::Skip, overlap: OverlapPolicy::Earlier },
            catch_up: MissedOccurrencePolicy::Latest, concurrent: ConcurrentOccurrencePolicy::Skip, deadline_after: Duration::from_secs(60) };
        let zone = match FixedOffsetZone::east_seconds(0) { Ok(zone) => zone, Err(error) => effect_die! { defect: effect::Defect::new(format!("UTC café clock: {error:?}")), }?, };
        let due = effect_from_result! {
            once;
            result: schedule.plan_due(
                UtcMillis::new(17 * 60 * 60 * 1000 - 1), closing_time, &zone,
                CronSearchBudget {
                    days: NonZeroUsize::MIN.saturating_add(2),
                    candidates: NonZeroUsize::MIN.saturating_add(3),
                },
                false,
            ),
            on_error: ClosingProblem::Calendar,
        }?;
        for occurrence in due {
            let written = writeln!(std::io::stdout().lock(), "The daily 17:00 UTC closing task is due ({:?}).", occurrence.disposition);
            match written { Ok(()) => (), Err(error) => effect_die! { defect: effect::Defect::from_io(error), }?, }
            let closing_entity_type = match ClusterEntityType::new("cafe-closing-shift") { Ok(value) => value, Err(error) => effect_die! { defect: effect::Defect::new(format!("closing type: {error:?}")), }?, };
            let closing_entity_key = match key("front-counter-close") { Ok(value) => value, Err(error) => effect_die! { defect: error, }?, };
            let closing_shard_key = match key("cafe") { Ok(value) => value, Err(error) => effect_die! { defect: error, }?, };
            let closing_owner_key = match key("sam-closing-shift") { Ok(value) => value, Err(error) => effect_die! { defect: error, }?, };
            let closed = effect_map_error! {
                program: singleton! {
                singleton: singleton! {
                    address: ClusterAddress {
                    entity_type: closing_entity_type,
                    entity: ClusterEntityId::from_stable(closing_entity_key), shard: ClusterShardId::from_stable(closing_shard_key) }, },
                activation: ActivationId::from_stable(closing_owner_key), lease_until: UtcMillis::new(17 * 60 * 60 * 1000 + 100),
                run: |_: ClusterOwner| service! {
                    env: |cafe: &CoffeeShop| ClosingSummary {
                    barista: "Sam".into(), waiting_cups: cafe.services.cups,
                }, },
            }, map: ClosingProblem::Closing, }?;
            match closed {
                SingletonOutcome::Ran(summary) => {
                    let written = writeln!(std::io::stdout().lock(), "{} files the closing checklist: {} cups awaiting pickup; contact the waiting customer before locking up.", summary.barista, summary.waiting_cups);
                    match written { Ok(()) => (), Err(error) => effect_die! { defect: effect::Defect::from_io(error), }?, }
                }
                SingletonOutcome::Busy(_) => {
                    let written = writeln!(std::io::stdout().lock(), "Another barista is completing the closing sheet.");
                    match written { Ok(()) => (), Err(error) => effect_die! { defect: effect::Defect::from_io(error), }?, }
                }
            }
        }
    }
}
/// Select local providers, then run one finite closing shift.
fn main() -> Result<(), Box<dyn std::error::Error>> {
    let backing = program_memory::initialize(64 * 1024 * 1024)?;
    let activation_region = effect::memory::RegionId::named("cafe-activation");
    let activation_bytes = cafe_support::activation_capacity()
        .storage_bytes()?
        .checked_add(effect::memory::Bytes::new(32 * 1024))?;
    let activation_memory = effect::memory::MemoryPlan::new(
        activation_bytes,
        &[effect::memory::Partition {
            id: activation_region,
            capacity: activation_bytes,
        }],
    )?
    .metadata(activation_region)?
    .alignment(64)?
    .prepare_in(backing)?;
    let activation = std::sync::Arc::new(effect::cluster! {
        memory: &activation_memory,
        region: activation_region,
        store_capacity: cafe_support::activation_capacity(),
    }?);
    let buffers = Arc::new(activation_memory.buffers(
        activation_region,
        3,
        effect::memory::Bytes::new(8192),
    )?);
    let _activation_memory = activation_memory.seal();
    let cafe: Arc<CoffeeShop> = Cafe::open(
        OrderPad {
            number: "104".into(),
            customer: "Maya".into(),
            cups: 2,
        },
        NonZeroUsize::MIN.saturating_add(15),
        NonZeroUsize::MIN.saturating_add(3),
        activation,
    )?;
    let control = Arc::new(program_memory::scoped(
        backing,
        "coffee-shop-close",
        ClosingProblem::Memory,
    )?);
    let program = closing_shift(&control, buffers);
    match futures_executor::block_on(
        program.run_with_frames(cafe.clone(), control.frames.try_clone()?),
    ) {
        Exit::Success(()) => (),
        exit @ (Exit::Fail(_) | Exit::Die(_) | Exit::Interrupted | Exit::FinalizationFailed(_)) => {
            return Err(format!("Café closing failed: {exit:?}").into());
        }
    }
    cafe.base
        .finish()
        .map_err(|error| error.message().to_owned())?;
    Ok(())
}
