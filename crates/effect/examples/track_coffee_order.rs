//! Replay one ticket's accepted/preparing/ready history to its customer.
//!
//! Run: `cargo +1.100.0 run -p effect --example track_coffee_order`.
//! Input: a request for ticket ` 104 ` and Maya's saved two-cup order.
//! Output: accepted, preparing, then Maya's pickup announcement. The inline
//! middleware normalizes the number and displays each pulled status exactly once.
//! This local history demonstration makes no claim to control a coffee machine.

#[path = "support/program_memory.rs"]
mod program_memory;

use effect::effect_die;
pub mod cafe_support;
use std::num::NonZeroUsize;
pub mod order_tracking;
use cafe_support::transport::{Session, stream_request};
use cafe_support::{Cafe, limits, parse_policy, rpc_policy};
use effect::memory::{Bytes, MemoryPlan, Partition, RegionId};
use effect::rpc::{
    OperationId, RpcStreamMiddlewareError, RpcStreamProtocol, RpcStreamProtocolError,
    RpcStreamServerError, RpcVersion,
};
use effect::{
    Effect, Exit, effect, rpc_stream_middleware, rpc_stream_operation, rpc_stream_protocol,
    schema_enum,
};
use order_tracking::{
    CoffeeShop, Drink, FindOrder, OrderDesk, OrderProblem, OrderStatus, OrderTicket, Stage,
    TrackedOrder, find_schema, problem_schema, status_history, status_schema,
};
use std::io::Write;
use std::{
    collections::BTreeMap,
    num::NonZeroU32,
    sync::{Arc, Mutex},
};

/// A single subscription owns normalization, pull-driven display and terminal pickup.
fn follow_order(
    storage: &effect::EffectConstruction<CoffeeShop, RpcStreamServerError<StatusError, ()>>,
    execution: effect::PreparedScopedExecution<RpcStreamServerError<StatusError, ()>>,
) -> Effect<(), RpcStreamProtocolError<StatusError, ()>, CoffeeShop> {
    let construction = effect! { retain_construction; storage: storage, };
    effect! {
        let construction = construction.clone();
        let execution = execution.try_clone();
        let execution = effect::effect_from_result! {
            once; result: execution.map_err(|error| RpcStreamProtocolError::Server(RpcStreamServerError::Memory(error))),
        }?;
        let storage = effect::effect_map_error! { program: construction, map: RpcStreamProtocolError::Server, }?;
        let watch_operation_id = match OperationId::new("follow-pickup") { Ok(value) => value, Err(error) => effect_die! { defect: effect::Defect::new(format!("operation: {error:?}")), }?, };
        let lookup_codec = match find_schema() { Ok(value) => value, Err(error) => effect_die! { defect: error, }?, };
        let status = match status_schema() { Ok(value) => value, Err(error) => effect_die! { defect: error, }?, };
        let problem = match problem_schema() { Ok(value) => value, Err(error) => effect_die! { defect: error, }?, };
        let watch = rpc_stream_operation! {
            id: watch_operation_id,
            version: RpcVersion::new(NonZeroU32::MIN), request: lookup_codec,
            chunk: status.clone(), terminal: status, error: problem.clone(), limits: limits(),
            handler: |request: FindOrder, _context| {
                effect! {
                    bind; program: status_history(request), body: |mut history: Vec<OrderStatus>| {
                        let terminal = history.pop();
                        terminal.map_or_else(
                            || effect::effect_fail! { error: OrderProblem::NoHistory, },
                            |terminal| {
                                effect::effect_sync! {
                                    once; body: move || rpc_stream_operation! {
                                        finite; chunks: history, terminal: terminal,
                                        exhausted: effect::Defect::new("coffee order has no further status updates"),
                                    },
                                }
                            },
                        )
                    },
                }
            },
            project: |env: &CoffeeShop| env.services.clone(),

        };
        let errors = match schema_enum! {
            enum StatusError {
                Before(problem.clone()) => "request",
                Domain(problem.clone()) => "lookup",
                Chunk(problem.clone()) => "display",
                Terminal(problem.clone()) => "pickup",
            } tag_field: "phase", content_field: "problem", policy: parse_policy()
        } { Ok(errors) => errors, Err(error) => effect_die! { defect: effect::Defect::new(format!("middleware codec: {error:?}")), }?, };
        let watch = rpc_stream_middleware! {
            handler: watch, error_codec: errors,
            before: |request: FindOrder| -> Effect<FindOrder, OrderProblem, CoffeeShop> {
                effect::effect_sync! {
                    once; body: move || FindOrder {
                    number: request.number.trim().to_owned(),
                }, }
            },
            chunk: |status: OrderStatus| -> Effect<OrderStatus, OrderProblem, CoffeeShop> {
                display_status(status, |status, out| writeln!(out, "Ticket 104: {status:?}."))
            },
            terminal: |status: OrderStatus| -> Effect<OrderStatus, OrderProblem, CoffeeShop> {
                display_status(status, |status, out| match status {
                    OrderStatus::Ready { customer, cups } =>
                        writeln!(out, "{customer}, your {cups} cups are ready at pickup."),
                    OrderStatus::Accepted | OrderStatus::Preparing => Ok(()),
                })
            },

        };
        let encoded = stream_request(watch.operation(), "maya-phone", &FindOrder { number: " 104 ".into() });
        let encoded = match encoded { Ok(encoded) => encoded, Err(error) => effect_die! { defect: error, }?, };
        let phone = Session::new(encoded);
        let protocol: RpcStreamProtocol<StatusError, (), CoffeeShop, Session> = match rpc_stream_protocol! {
            storage: &storage, execution: &execution, policy: rpc_policy(), handlers: [watch],
        } { Ok(value) => value, Err(error) => effect_die! { defect: effect::Defect::new(format!("pickup status protocol: {error:?}")), }?, };
        protocol.serve(phone.clone())?;
        assert!(phone.is_closed(), "the phone session closes after its terminal status");
    }
}
fn display_status(
    status: OrderStatus,
    display: fn(&OrderStatus, &mut std::io::StdoutLock<'_>) -> std::io::Result<()>,
) -> Effect<OrderStatus, OrderProblem, CoffeeShop> {
    let output = effect::effect_sync! {
        once; body: move || {
        match display(&status, &mut std::io::stdout().lock()) {
            Ok(()) => Exit::Success(status),
            Err(error) => Exit::Die(effect::Defect::from_io(error)),
        }
    }, };
    effect! { bind; program: output, body: |outcome| effect! { from_exit_once; exit: outcome, }, }
}
/// The display keeps the request, lookup, chunk and terminal error phases distinct.
type StatusError = RpcStreamMiddlewareError<OrderProblem, OrderProblem>;
/// Supply an existing ticket and run the subscription with one explicit R.
fn main() -> Result<(), Box<dyn std::error::Error>> {
    let backing = program_memory::initialize(64 * 1024 * 1024)?;
    let region = RegionId::named("track-coffee-order");
    let bytes = cafe_support::activation_capacity()
        .storage_bytes()?
        .checked_add(Bytes::new(32 * 1024))?;
    let memory = MemoryPlan::new(
        bytes,
        &[Partition {
            id: region,
            capacity: bytes,
        }],
    )?
    .metadata(region)?
    .alignment(64)?
    .prepare_in(backing)?;
    let activation = Arc::new(effect::cluster! {
        memory: &memory,
        region: region,
        store_capacity: cafe_support::activation_capacity(),
    }?);
    let _memory = memory.seal();
    let env: Arc<CoffeeShop> = Cafe::open(
        OrderDesk {
            tickets: Mutex::new(BTreeMap::from([(
                "104".into(),
                TrackedOrder {
                    ticket: OrderTicket {
                        number: "104".into(),
                        customer: "Maya".into(),
                        drink: Drink::OatLatte,
                        quantity: 2,
                    },
                    history: vec![Stage::Accepted, Stage::Preparing, Stage::Ready],
                },
            )])),
        },
        NonZeroUsize::MIN.saturating_add(15),
        NonZeroUsize::MIN.saturating_add(3),
        activation,
    )?;
    let control =
        program_memory::scoped(backing, "coffee-order-stream", RpcStreamServerError::Memory)?;
    let program = follow_order(&control.storage, control.execution);
    let result = futures_executor::block_on(program.run_with_frames(env.clone(), control.frames));
    env.base
        .finish()
        .map_err(|error| error.message().to_owned())?;
    match result {
        Exit::Success(()) => (),
        other
        @ (Exit::Fail(_) | Exit::Die(_) | Exit::Interrupted | Exit::FinalizationFailed(_)) => {
            return Err(format!("order tracking failed: {other:?}").into());
        }
    }
    Ok(())
}
