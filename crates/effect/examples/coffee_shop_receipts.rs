//! Maya and Lee receive receipts; the café builds its receipt book and daily sales total.
//!
//! Run: `cargo +1.100.0 run -p effect --example coffee_shop_receipts`.
//! Add `-- --book` to print the detailed receipt book instead of the daily total.
//! Input: Maya buys two 475-cent lattes; Lee buys one 325-cent americano.
//! Expected daily total: two receipts, three drinks, 1275 cents ($12.75).
//! `CoffeeOrder`, `Receipt`, and `SalesBook` are application models. Effect supplies
//! event codecs, journal commits, grouping, and atomic projection checkpoints.
//! The journal/store are local to this process; no payment is collected.

#[path = "support/program_memory.rs"]
mod program_memory;

use effect::{effect_die, effect_map_error};
pub mod cafe_support;
use cafe_support::{Cafe, binary, binary_limits, key, parse_policy};
use effect::eventlog::{
    AggregateId, EventCodecError, EventCommitPolicy, EventDefinition, EventGroupId,
    EventHandlerContext, EventId, EventJournalId, EventRunError, EventRunOutcome, EventTag,
    EventVersion, JournalCursor, JournalEntry, JournalStream, MemoryJournalError,
    MemoryProjectionError, ProjectionAdvance, ProjectionAdvanceError, ProjectionCaseError,
    ProjectionId, ProjectionKey, ProjectionVersion,
};
use effect::{
    Effect, Exit, JsonValue, PureCodec, UtcMillis, effect, event, event_group, handled_event,
    json_i64, json_string, projection, schema, schema_enum,
};
use std::collections::BTreeMap;
use std::convert::Infallible;
use std::io::Write;
use std::num::NonZeroU32;
use std::num::NonZeroUsize;
use std::sync::Arc;

/// The real order information needed to issue a café receipt.
#[derive(Debug)]
pub struct CoffeeOrder {
    /// Pickup ticket number printed on the receipt.
    number: String,
    /// Customer's pickup name.
    customer: String,
    /// Name of the ordered drink.
    drink: String,
    /// Number of cups served.
    quantity: i64,
    /// Integral price of one cup, in cents.
    unit_cents: i64,
}
/// A customer's receipt is separate from event/journal metadata.
#[derive(Clone, Debug)]
pub struct Receipt {
    /// Original pickup ticket number.
    number: String,
    /// Customer to whom the receipt belongs.
    customer: String,
    /// Description of the served drink.
    drink: String,
    /// Cup count charged by this receipt.
    cups: i64,
    /// Integral amount, in cents.
    total_cents: i64,
}
/// Staff's reconstructed receipt book and its daily sales figures.
#[derive(Clone, Debug, Default)]
pub struct SalesBook {
    /// Actual customer receipts in journal order.
    receipts: Vec<Receipt>,
    /// Total cups served.
    drinks: i64,
    /// Sum of integral receipt amounts, in cents.
    total_cents: i64,
}
/// Business rejection carried by an event outcome.
#[derive(Debug)]
pub enum ReceiptProblem {
    /// A receipt cannot charge zero or a negative number of cups.
    InvalidQuantity,
    /// A receipt cannot use a negative price.
    InvalidPrice,
}
/// A projection retains malformed records and rejected receipts as distinct problems.
#[derive(Debug)]
pub enum BookProblem {
    /// The journal value does not match a registered receipt codec.
    Codec(EventCodecError),
    /// A rejected receipt cannot be counted as a sale.
    Receipt(ReceiptProblem),
}
/// Event and both projection forms preserve their concrete failure channels.
#[derive(Debug)]
pub enum SalesProblem {
    /// Caller-owned execution storage could not admit a frame.
    Memory(effect::memory::MemoryError),
    /// Committing a customer receipt failed.
    Receipt(EventRunError<MemoryJournalError, Infallible>),
    /// Reconstructing the raw receipt book failed.
    Book(ProjectionAdvanceError<MemoryJournalError, MemoryProjectionError, BookProblem>),
    /// Reconstructing typed daily sales failed.
    Sales(
        ProjectionAdvanceError<
            MemoryJournalError,
            MemoryProjectionError,
            ProjectionCaseError<BookProblem>,
        >,
    ),
}
/// R selects the authoritative local journal and a `SalesBook` projection store.
type CoffeeShop = Cafe<(), SalesBook>;
/// Bundled codecs and wire identities for one receipt event channel.
struct ReceiptCodecs {
    order: PureCodec<CoffeeOrder, JsonValue>,
    receipt: PureCodec<Receipt, JsonValue>,
    problem: PureCodec<ReceiptProblem, JsonValue>,
    payload_identity: effect::encoding::BinaryIdentity,
    success_identity: effect::encoding::BinaryIdentity,
    error_identity: effect::encoding::BinaryIdentity,
}
fn receipt_codecs() -> Result<ReceiptCodecs, effect::Defect> {
    Ok(ReceiptCodecs {
        order: order_schema()?,
        receipt: receipt_schema()?,
        problem: problem_schema()?,
        payload_identity: binary("receipt-order")?,
        success_identity: binary("customer-receipt")?,
        error_identity: binary("receipt-problem")?,
    })
}
/// Real order payload shared by mobile and counter receipt events.
fn order_schema() -> Result<PureCodec<CoffeeOrder, JsonValue>, effect::Defect> {
    schema! {
        struct CoffeeOrder { number: json_string(), customer: json_string(), drink: json_string(), quantity: json_i64(), unit_cents: json_i64() }
        policy: parse_policy()
    }.map_err(|error| effect::Defect::new(format!("receipt order schema: {error:?}")))
}
/// Receipt success values include explicit money units and customer details.
fn receipt_schema() -> Result<PureCodec<Receipt, JsonValue>, effect::Defect> {
    schema! {
        struct Receipt { number: json_string(), customer: json_string(), drink: json_string(), cups: json_i64(), total_cents: json_i64() }
        policy: parse_policy()
    }.map_err(|error| effect::Defect::new(format!("receipt schema: {error:?}")))
}
/// Receipt business errors are recorded with their actual variant.
fn problem_schema() -> Result<PureCodec<ReceiptProblem, JsonValue>, effect::Defect> {
    schema_enum! {
        enum ReceiptProblem { InvalidQuantity => "invalid-quantity", InvalidPrice => "invalid-price" }
        tag_field: "problem", content_field: "details", policy: parse_policy()
    }
    .map_err(|error| effect::Defect::new(format!("receipt problem schema: {error:?}")))
}
/// Application calculation produces a receipt, without an executor or journal façade.
fn issue_receipt(order: &CoffeeOrder) -> Result<Receipt, ReceiptProblem> {
    if order.quantity <= 0 {
        return Err(ReceiptProblem::InvalidQuantity);
    }
    if order.unit_cents < 0 {
        return Err(ReceiptProblem::InvalidPrice);
    }
    Ok(Receipt {
        number: order.number.clone(),
        customer: order.customer.clone(),
        drink: order.drink.clone(),
        cups: order.quantity,
        total_cents: order.quantity * order.unit_cents,
    })
}
/// Pure business fold counts only successfully issued receipts.
fn add_receipt(
    book: &SalesBook,
    receipt: Result<Receipt, ReceiptProblem>,
) -> Result<SalesBook, BookProblem> {
    let receipt = receipt.map_err(BookProblem::Receipt)?;
    let mut next = book.clone();
    next.drinks += receipt.cups;
    next.total_cents += receipt.total_cents;
    next.receipts.push(receipt);
    Ok(next)
}
/// Typed-case helper keeps payload and decoded outcome visible to a staff reader.
fn count_sale(
    book: &SalesBook,
    _order: CoffeeOrder,
    receipt: Result<Receipt, ReceiptProblem>,
) -> Result<SalesBook, BookProblem> {
    add_receipt(book, receipt)
}
/// Daily aggregate joins the two customer channels into one café sales stream.
fn sales_day() -> Result<AggregateId, effect::Defect> {
    key("today-coffee-sales").map(AggregateId::from_stable)
}
/// Human-facing receipt formatting always names the cent-to-dollar conversion.
fn show_receipt(receipt: &Receipt) -> Result<(), effect::Defect> {
    writeln!(
        std::io::stdout().lock(),
        "Receipt {} — {}: {} {} cup(s), ${}.{:02}.",
        receipt.number,
        receipt.customer,
        receipt.cups,
        receipt.drink,
        receipt.total_cents / 100,
        receipt.total_cents % 100
    )
    .map_err(effect::Defect::from_io)
}
fn show_outcome(outcome: &EventRunOutcome<Receipt, ReceiptProblem>) -> Result<(), effect::Defect> {
    if let EventRunOutcome::Committed {
        result: Ok(receipt),
        ..
    } = outcome
    {
        show_receipt(receipt)
    } else {
        writeln!(
            std::io::stdout().lock(),
            "The café could not issue this receipt."
        )
        .map_err(effect::Defect::from_io)
    }
}
fn show_register_book(book: &SalesBook) -> Result<(), effect::Defect> {
    writeln!(std::io::stdout().lock(), "Sam's register book lists:")
        .map_err(effect::Defect::from_io)?;
    for receipt in &book.receipts {
        show_receipt(receipt)?;
    }
    Ok(())
}
fn show_daily_sales(book: &SalesBook) -> Result<(), effect::Defect> {
    writeln!(
        std::io::stdout().lock(),
        "Daily café sales: {} receipts, {} drinks, ${}.{:02}.",
        book.receipts.len(),
        book.drinks,
        book.total_cents / 100,
        book.total_cents % 100
    )
    .map_err(effect::Defect::from_io)
}
fn advance_staff_views(
    detailed: bool,
    group: EventGroupId,
    stream: JournalStream,
    mobile: EventDefinition<CoffeeOrder, Receipt, ReceiptProblem>,
    counter_definition: EventDefinition<CoffeeOrder, Receipt, ReceiptProblem>,
) -> Effect<(), SalesProblem, CoffeeShop> {
    effect! {
        let group = group.clone();
        let stream = stream.clone();
        let mobile = mobile.clone();
        let counter_definition = counter_definition.clone();
        let raw_mobile = mobile.clone();
        let raw_counter = counter_definition.clone();
        let mobile_tag = match EventTag::new("mobile-receipt") { Ok(value) => value, Err(error) => effect_die! { defect: effect::Defect::new(format!("tag: {error:?}")), }?, };
        let counter_tag = match EventTag::new("counter-receipt") { Ok(value) => value, Err(error) => effect_die! { defect: effect::Defect::new(format!("tag: {error:?}")), }?, };
        let accepted = BTreeMap::from([
            ((group.clone(), mobile_tag), EventVersion::new(NonZeroU32::MIN)),
            ((group, counter_tag), EventVersion::new(NonZeroU32::MIN)),
        ]);
        let receipt_book_key = match key("register-receipt-book") { Ok(value) => value, Err(error) => effect_die! { defect: error, }?, };
        let register_book = projection! {
            key: ProjectionKey { id: ProjectionId::from_stable(receipt_book_key), stream: stream.clone() },
            version: ProjectionVersion::new(NonZeroU32::MIN), accepted: accepted, initial: SalesBook::default,
            fold |book: &SalesBook, entry: &JournalEntry| {
                let definition = if entry.event.tag.as_str() == "mobile-receipt" { &raw_mobile } else { &raw_counter };
                let receipt = definition.decode_outcome(&entry.event).map_err(BookProblem::Codec)?;
                add_receipt(book, receipt)
            }
        };
        let daily_sales_key = match key("daily-drink-sales") { Ok(value) => value, Err(error) => effect_die! { defect: error, }?, };
        let daily_sales = match projection! {
            key: ProjectionKey { id: ProjectionId::from_stable(daily_sales_key), stream },
            version: ProjectionVersion::new(NonZeroU32::MIN), initial: SalesBook::default,
            cases: [mobile => count_sale, counter_definition => |book: &SalesBook, _order: CoffeeOrder, receipt: Result<Receipt, ReceiptProblem>| add_receipt(book, receipt)]
        } { Ok(value) => value, Err(error) => effect_die! { defect: effect::Defect::new(format!("daily sales cases: {error:?}")), }?, };
        if detailed {
            let advance = effect_map_error! { program: register_book.advance(NonZeroUsize::MIN.saturating_add(3)), map: SalesProblem::Book, }?;
            if let ProjectionAdvance::Advanced { snapshot, .. } = advance {
                let shown = show_register_book(&snapshot.state);
                match shown { Ok(()) => (), Err(error) => effect_die! { defect: error, }?, }
            }
        } else {
            let advance = effect_map_error! { program: daily_sales.advance(NonZeroUsize::MIN.saturating_add(3)), map: SalesProblem::Sales, }?;
            if let ProjectionAdvance::Advanced { snapshot, .. } = advance {
                let shown = show_daily_sales(&snapshot.state);
                match shown { Ok(()) => (), Err(error) => effect_die! { defect: error, }?, }
            }
        }
    }
}
/// Commit two customer receipts and build independently checkpointed staff views.
fn receipt_book(
    detailed: bool,
    control: &program_memory::ScopedExecution<CoffeeShop, SalesProblem>,
) -> Effect<(), SalesProblem, CoffeeShop> {
    effect! {
        storage: &control.storage;
        scopes: &control.scopes;
        let day = match sales_day() { Ok(day) => day, Err(error) => effect_die! { defect: error, }?, };
        let mobile_day = day.clone(); let counter_day = day.clone();
        let group = match EventGroupId::new("coffee-shop-receipts") { Ok(value) => value, Err(error) => effect_die! { defect: effect::Defect::new(format!("receipt group: {error:?}")), }?, };
        let mobile_tag = match EventTag::new("mobile-receipt") { Ok(value) => value, Err(error) => effect_die! { defect: effect::Defect::new(format!("event tag: {error:?}")), }?, };
        let mobile_codecs = match receipt_codecs() { Ok(value) => value, Err(error) => effect_die! { defect: error, }?, };
        let mobile = event! {
            group: group.clone(), tag: mobile_tag, version: EventVersion::new(NonZeroU32::MIN),
            payload: mobile_codecs.order, success: mobile_codecs.receipt, error: mobile_codecs.problem,
            payload_identity: mobile_codecs.payload_identity, success_identity: mobile_codecs.success_identity,
            error_identity: mobile_codecs.error_identity, limits: binary_limits() };
        let mobile_receipt = handled_event! {
            definition: mobile.clone(), aggregate: move |_: &CoffeeOrder| mobile_day.clone(), commit: EventCommitPolicy::SuccessOnly,
            handler: |order: Arc<CoffeeOrder>| -> Effect<Result<Receipt, ReceiptProblem>, Infallible, CoffeeShop> {
                effect::effect_sync! { once; body: move || issue_receipt(&order), }
            }
        };
        let counter_tag = match EventTag::new("counter-receipt") { Ok(value) => value, Err(error) => effect_die! { defect: effect::Defect::new(format!("event tag: {error:?}")), }?, };
        let counter_codecs = match receipt_codecs() { Ok(value) => value, Err(error) => effect_die! { defect: error, }?, };
        let counter = event! {
            group: group.clone(), tag: counter_tag, version: EventVersion::new(NonZeroU32::MIN),
            payload: counter_codecs.order, success: counter_codecs.receipt, error: counter_codecs.problem,
            payload_identity: counter_codecs.payload_identity, success_identity: counter_codecs.success_identity,
            error_identity: counter_codecs.error_identity, limits: binary_limits(), aggregate: move |_: &CoffeeOrder| counter_day.clone() };
        let counter_receipt = handled_event! {
            definition: counter, commit: EventCommitPolicy::SuccessOnly,
            handler: |context: EventHandlerContext, order: Arc<CoffeeOrder>| -> Effect<Result<Receipt, ReceiptProblem>, Infallible, CoffeeShop> {
                let output = effect::effect_sync! {
                    once; body: move || {
                    match writeln!(std::io::stdout().lock(), "Sam files counter ticket {} after {} earlier sale(s).", order.number, context.expected.value()) {
                        Ok(()) => Exit::Success(issue_receipt(&order)),
                        Err(error) => Exit::Die(effect::Defect::from_io(error)),
                    }
                }, };
                effect! { bind; program: output, body: |outcome| effect! { from_exit_once; exit: outcome, }, }
            }
        };
        let channels = match event_group! { group: group.clone(), events: [&mobile, &counter_receipt] } { Ok(value) => value, Err(error) => effect_die! { defect: effect::Defect::new(format!("receipt channels: {error:?}")), }?, };
        let written = writeln!(std::io::stdout().lock(), "The café accepts mobile and counter receipts in {}.", channels.id().as_str());
        match written { Ok(()) => (), Err(error) => effect_die! { defect: effect::Defect::from_io(error), }?, }
        let journal = EventJournalId::from_stable(match key("coffee-register") { Ok(value) => value, Err(error) => effect_die! { defect: error, }?, });
        let mobile_event_key = match key("receipt-104") { Ok(value) => value, Err(error) => effect_die! { defect: error, }?, };
        let mobile_outcome = effect_map_error! {
            program: mobile_receipt.execute(journal.clone(), EventId::from_stable(mobile_event_key), JournalCursor::new(0), UtcMillis::new(0),
                Arc::new(CoffeeOrder { number: "104".into(), customer: "Maya".into(), drink: "oat latte".into(), quantity: 2, unit_cents: 475 })),
            map: SalesProblem::Receipt,
        }?;
        let counter_event_key = match key("receipt-105") { Ok(value) => value, Err(error) => effect_die! { defect: error, }?, };
        let counter_outcome = effect_map_error! {
            program: counter_receipt.execute(journal.clone(), EventId::from_stable(counter_event_key), JournalCursor::new(1), UtcMillis::new(1),
                Arc::new(CoffeeOrder { number: "105".into(), customer: "Lee".into(), drink: "americano".into(), quantity: 1, unit_cents: 325 })),
            map: SalesProblem::Receipt,
        }?;
        for outcome in [&mobile_outcome, &counter_outcome] {
            let shown = show_outcome(outcome);
            match shown { Ok(()) => (), Err(error) => effect_die! { defect: error, }?, }
        }
        let counter_definition = counter_receipt.definition().clone();
        advance_staff_views(detailed, group, JournalStream { journal, aggregate: day }, mobile, counter_definition)?;
    }
}
/// Execute the complete receipt story using local journal/projection capabilities.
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
    let _activation_memory = activation_memory.seal();
    let cafe: Arc<CoffeeShop> = Cafe::open(
        (),
        NonZeroUsize::MIN.saturating_add(15),
        NonZeroUsize::MIN.saturating_add(3),
        activation,
    )?;
    let control = Arc::new(program_memory::scoped(
        backing,
        "receipt-book",
        SalesProblem::Memory,
    )?);
    let program = receipt_book(
        std::env::args().skip(1).any(|arg| arg == "--book"),
        &control,
    );
    match futures_executor::block_on(
        program.run_with_frames(cafe.clone(), control.frames.try_clone()?),
    ) {
        Exit::Success(()) => (),
        exit @ (Exit::Fail(_) | Exit::Die(_) | Exit::Interrupted | Exit::FinalizationFailed(_)) => {
            return Err(format!("Café receipts failed: {exit:?}").into());
        }
    }
    cafe.base
        .finish()
        .map_err(|error| error.message().to_owned())?;
    Ok(())
}
