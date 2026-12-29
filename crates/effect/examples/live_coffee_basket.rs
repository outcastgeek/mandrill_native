//! Maya adds and removes drinks, reserves stock, and restores her saved basket.
//!
//! Run: `cargo +1.100.0 run -p effect --example live_coffee_basket`.
//! `Basket`, `BasketTotal`, and `Stock` are café models. Effect supplies tracked reads,
//! atomic stock commits, reactive query subscriptions, and hydration boundaries.
//! Expected totals: 3 drinks/$12.75, then 2/$8.00; restored basket is 2/$8.00.
//! Reservation leaves 3 americanos/2 oat lattes; restock adds one oat-latte portion.

use effect::memory::{
    Bytes, FramePool, Memory, MemoryConfiguration, MemoryPolicy, Partition, ProgramAllocator,
    RegionId, RunFrames, StaticBootstrap,
};
use effect::{effect_die, effect_map, effect_map_error};
pub mod cafe_support;
use cafe_support::{Cafe, key, limits, parse_policy};
use effect::persistence::RecordVersion;
use effect::reactivity::{
    AsyncResult, AsyncResultPhase, Atom, AtomError, AtomId, AtomMemory, AtomReadContext, AtomRef,
    AtomRefError, AtomRefMemory, AtomRegistry, AtomRegistryError, AtomRegistryMemory,
    AtomRegistryMemoryCapacity, EffectStreamSource, HydrationConflictPolicy, HydrationError,
    HydrationSchema, HydrationSet, InvalidationError, InvalidationKey, InvalidationMemory,
    InvalidationMemoryCapacity, InvalidationRegistry, ReactiveQuery, ReactiveQueryError,
    ReactiveQueryMemory, ReactiveQueryMemoryCapacity, ReactiveStateSource,
};
use effect::transaction;
use effect::transactional::{Transaction, TransactionError, TransactionPolicy, TxRef, TxValue};
use effect::{
    Chunk, Effect, Exit, PubSubError, PubSubOptions, PubSubOverflow, PubSubShutdown, ReplayPolicy,
    Scope, effect, effect_scope, hydration, json_i64, json_string, reactive_bridge,
    reactive_derived, reactive_query, reactive_source, schema, service, stream,
};
use std::io::Write;
use std::num::NonZeroUsize;
use std::sync::Arc;

/// Drinks Maya has selected; counts are quantities, never prices.
#[derive(Clone, Debug)]
pub struct Basket {
    /// Pickup name associated with this basket.
    customer: String,
    /// Americano cups at 325 cents each.
    americanos: i64,
    /// Oat latte cups at 475 cents each.
    oat_lattes: i64,
}
/// A tracked basket view with explicit monetary units.
#[derive(Debug)]
pub struct BasketTotal {
    /// Number of drinks selected.
    drinks: i64,
    /// Total price expressed in integral cents.
    cents: i64,
}
/// Available ingredients/cups at the café counter.
#[derive(Clone, Debug)]
pub struct Stock {
    /// Americano cups still available.
    americanos: i64,
    /// Oat latte portions still available.
    oat_lattes: i64,
}
/// Stock snapshots are immutable transaction values replaced by atomic commits.
impl TxValue for Stock {}
/// Customer feedback when a reservation cannot commit.
#[derive(Debug)]
pub enum StockProblem {
    /// Another customer has already taken the last requested drink.
    SoldOut,
}
/// A total calculation identifies a failed tracked basket dependency.
#[derive(Debug)]
pub enum BasketReadProblem {
    /// Original registry/read failure from this basket's dependency.
    Basket(AtomRefError),
}
/// Basket errors retain distinct model, hydration, query, and transaction channels.
#[derive(Debug)]
pub enum BasketProblem {
    /// Explicit shared ownership could not be retained within its capacity.
    Memory(effect::memory::MemoryError),
    /// The configured reactive graph refused registration or ownership.
    Registry(AtomRegistryError),
    /// The selected invalidation authority refused admission.
    Invalidation(InvalidationError),
    /// Reading or changing the basket failed.
    Basket(AtomRefError),
    /// The mapped total view failed while retaining its original tracked read error.
    View(AtomError<BasketReadProblem>),
    /// The customer's label dependency failed.
    Label(AtomError<AtomRefError>),
    /// Saving or restoring state failed.
    Saved(HydrationError),
    /// Atomic stock reservation failed.
    Stock(TransactionError<StockProblem>),
    /// Stock availability subscription failed.
    Query(ReactiveQueryError),
    /// External display stream failed.
    Display(PubSubError),
}
// This executable fixes its allocator-controlled budget before main. Bootstrap
// storage and metadata plus the global adapter count inside the same total.
const PROGRAM_BYTES: usize = 16 * 1024 * 1024;
const BOOTSTRAP_BYTES: usize = 256 * 1024;
const BACKING_BYTES: usize = PROGRAM_BYTES
    - std::mem::size_of::<StaticBootstrap<BOOTSTRAP_BYTES>>()
    - std::mem::size_of::<ProgramAllocator>();
const METADATA: RegionId = RegionId::named("metadata");
const RECIPES: RegionId = RegionId::named("recipes");
const CONTROLS: RegionId = RegionId::named("reactivity");
const PROCESS: RegionId = RegionId::named("process");
static BOOTSTRAP: StaticBootstrap<BOOTSTRAP_BYTES> = StaticBootstrap::new();
#[global_allocator]
static GLOBAL: ProgramAllocator = ProgramAllocator::with_bootstrap(&BOOTSTRAP);
static mut BACKING: [std::mem::MaybeUninit<u8>; BACKING_BYTES] =
    [std::mem::MaybeUninit::uninit(); BACKING_BYTES];
/// This example's explicit capabilities live in the existing café services field.
/// Shared café support and the other example entry points keep their own wiring.
struct ShopMemory {
    memory: Memory<'static>,
    recipes: FramePool<'static>,
    frames: RunFrames,
    registry: AtomRegistryMemory,
    invalidations: InvalidationMemory,
    basket: AtomRefMemory<Basket>,
    queries: ReactiveQueryMemory<Stock, TransactionError<StockProblem>>,
    query_scopes: effect::PreparedScopePool<ReactiveQueryError>,
    query_execution: effect::PreparedScopedExecution<ReactiveQueryError>,
    display_execution: effect::PreparedScopedExecution<PubSubError>,
    display_output: effect::PreparedChunkPool<effect::PubSubValue<Basket>>,
    total: AtomMemory<BasketTotal, BasketReadProblem, CoffeeShop>,
    label: AtomMemory<String, AtomRefError, CoffeeShop>,
}
type CoffeeShop = Cafe<ShopMemory>;
effect::memory! { capability CoffeeShop => self.services.memory; }
/// Keep checked aliases in the example's typed error channel before passing
/// owned handles into extracted helpers or opaque construction macros.
fn basket_owner<T: Send + 'static>(
    storage: &effect::EffectConstruction<CoffeeShop, BasketProblem>,
    owner: Result<T, effect::memory::MemoryError>,
) -> Effect<T, BasketProblem, CoffeeShop> {
    let owner = owner.map_err(BasketProblem::Memory);
    effect::effect_from_result! {once;storage: storage,result: owner,}
}
/// Four queued basket updates are enough for this customer's finite visit.
const fn basket_updates() -> PubSubOptions {
    PubSubOptions {
        capacity: NonZeroUsize::MIN.saturating_add(3),
        overflow: PubSubOverflow::Backpressure,
        replay: ReplayPolicy::None,
    }
}
/// Extracted tracked helper observes the basket through the caller's read context.
fn total_for(
    context: &AtomReadContext,
    basket: &AtomRef<Basket>,
) -> Effect<BasketTotal, BasketReadProblem, CoffeeShop> {
    let selected = effect_map_error! {
        program: context.read::<Basket, CoffeeShop>(basket), map: BasketReadProblem::Basket,
    };
    effect_map! {
        program: selected,
        map: |selected| BasketTotal {
            drinks: selected.americanos + selected.oat_lattes,
            cents: selected.americanos * 325 + selected.oat_lattes * 475,
        },
    }
}
/// Reserve all requested drinks together; no partial reservation is committed.
fn reserve_stock(stock: TxRef<Stock>, basket: &Basket) -> Transaction<Stock, StockProblem> {
    let americanos = basket.americanos;
    let oat_lattes = basket.oat_lattes;
    transaction! {
        let stock = stock.clone();
        let available = stock.read::<StockProblem>()?;
        if americanos > available.americanos || oat_lattes > available.oat_lattes {
            Transaction::fail_with(|| StockProblem::SoldOut)?;
        }
        let remaining = Stock {
            americanos: available.americanos - americanos,
            oat_lattes: available.oat_lattes - oat_lattes,
        };
        stock.write::<StockProblem>(Arc::new(remaining.clone()))?;
        remaining
    }
}
/// Show a settled stock result, then close this preview subscription.
struct StockDisplay {
    storage: effect::EffectConstruction<CoffeeShop, ReactiveQueryError>,
    scopes: effect::PreparedScopePool<ReactiveQueryError>,
    execution: effect::PreparedScopedExecution<ReactiveQueryError>,
}

fn show_stock(
    query: &ReactiveQuery<Stock, TransactionError<StockProblem>, CoffeeShop>,
    control: &Arc<StockDisplay>,
) -> Effect<(), ReactiveQueryError, CoffeeShop> {
    let shared_query = Arc::new(query.try_clone());
    let body_control = Arc::clone(control);
    effect_scope! {
        storage: &control.storage, execution: &control.execution,
        body: move |scope: Scope<ReactiveQueryError>| {
            let shared_scope = Arc::new(scope);
            let shared_query = Arc::clone(&shared_query);
            let body_control = Arc::clone(&body_control);
            effect! {
                storage: &body_control.storage;
                scopes: &body_control.scopes;
                let shared_scope = Arc::clone(&shared_scope);
                let shared_query = Arc::clone(&shared_query);
                let scope = effect::effect_from_result! {
                    once;
                    result: shared_scope.try_clone().map_err(ReactiveQueryError::Memory),
                }?;
                let query = effect::effect_from_result! {
                    once;
                    result: (*shared_query)
                        .as_ref()
                        .map_err(|error| *error)
                        .and_then(ReactiveQuery::try_clone)
                        .map_err(ReactiveQueryError::Memory),
                }?;
                let changes = query.stream();
                let reader = stream! { open_in; stream: changes, scope: scope, }?;
                let mut settled = false;
                while !settled {
                    match stream! { pull; reader: &reader, }? {
                        states @ (Chunk::One(_) | Chunk::Values(_)) => for state in states {
                            if state.phase() == AsyncResultPhase::Settled {
                                settled = true;
                                if let Some(stock) = state.current_success() {
                                    let text = match stock.with(|stock| format!("Counter stock: {} americanos, {} oat lattes.", stock.americanos, stock.oat_lattes)) { Ok(value) => value, Err(error) => effect_die! { defect: effect::Defect::new(format!("stock snapshot: {error:?}")), }?, };
                                    let written = writeln!(std::io::stdout().lock(), "{text}");
                                    match written { Ok(()) => (), Err(error) => effect_die! { defect: effect::Defect::from_io(error), }?, }
                                }
                            }
                        },
                        Chunk::End => break,
                    }
                }
            }
        },
    }
}
/// Refresh the tracked total and show what the customer sees.
fn show_basket(
    total: Atom<BasketTotal, BasketReadProblem, CoffeeShop>,
) -> Effect<(), AtomError<BasketReadProblem>, CoffeeShop> {
    effect! {
        let retained = total.try_clone().map_err(AtomError::Memory);
        let total = effect::effect_from_result! { once; result: retained, }?;
        total.refresh()?;
        let state = total.read()?;
        let text = state.current_success().ok_or_else(|| effect::Defect::new("refreshed basket"))
            .and_then(|snapshot| snapshot.with(|total| format!("Maya's basket: {} drinks, ${}.{:02}.", total.drinks, total.cents / 100, total.cents % 100)));
        let text = match text { Ok(text) => text, Err(error) => effect_die! { defect: error, }?, };
        let written = writeln!(std::io::stdout().lock(), "{text}");
        match written { Ok(()) => (), Err(error) => effect_die! { defect: effect::Defect::from_io(error), }?, };
    }
}
/// Replay finite customer display changes from owned application snapshots.
fn basket_history(
    history: Arc<Vec<effect::PubSubValue<Basket>>>,
) -> effect::Stream<effect::PubSubValue<Basket>, PubSubError, CoffeeShop> {
    let entries = stream! {
        iterable: move || {
        let history = Arc::clone(&history);
        let mut next = 0;
        std::iter::from_fn(move || {
            let basket = history.get(next).map(effect::PubSubValue::try_clone);
            if basket.is_some() { next += 1; }
            basket
        })
    },};
    stream! {
        map_effect; stream: entries, map_effect: |entry: Result<effect::PubSubValue<Basket>, effect::memory::MemoryError>| {
        effect::effect_from_result! { once; result: entry.map_err(PubSubError::Memory), }
    },}
}
type BasketStorage = effect::EffectConstruction<CoffeeShop, BasketProblem>;

fn verify_restock_and_sold_out(
    stock: TxRef<Stock>,
    policy: TransactionPolicy,
) -> Effect<(), BasketProblem, CoffeeShop> {
    effect! {
        let stock = stock.clone();
        effect_map_error! {
            program: transaction! {
                atomically;
                program: transaction! {
                    update; reference: stock,
                    update |available: &Stock| { Ok::<_, StockProblem>(Stock { americanos: available.americanos, oat_lattes: available.oat_lattes + 1 }) },
                },
                policy: policy,
            },
            map: BasketProblem::Stock,
        }?;
        let replenished = effect_map_error! {
            program: transaction! { atomically; program: stock.read::<StockProblem>(), policy: policy, },
            map: BasketProblem::Stock,
        }?;
        let written = writeln!(std::io::stdout().lock(), "Staff restocks one oat-latte portion; {} are now available.", replenished.oat_lattes);
        match written { Ok(()) => (), Err(error) => effect_die! { defect: effect::Defect::from_io(error), }?, };
        let excessive = Basket { customer: "Maya".into(), americanos: 0, oat_lattes: 10 };
        let rejected = effect_map_error! {
            program: effect! {
                either;
                program: transaction! { atomically; program: reserve_stock(stock.clone(), &excessive), policy: policy, },
            },
            map: BasketProblem::Stock,
        }?;
        assert!(matches!(rejected, Err(TransactionError::Domain(StockProblem::SoldOut))));
        let unchanged = effect_map_error! {
            program: transaction! { atomically; program: stock.read::<StockProblem>(), policy: policy, },
            map: BasketProblem::Stock,
        }?;
        assert_eq!((unchanged.americanos, unchanged.oat_lattes), (replenished.americanos, replenished.oat_lattes));
        let written = writeln!(std::io::stdout().lock(), "A larger request is rejected as SoldOut; stock remains {} americanos and {} oat-latte portions.", unchanged.americanos, unchanged.oat_lattes);
        match written { Ok(()) => (), Err(error) => effect_die! { defect: effect::Defect::from_io(error), }?, };
    }
}

fn exercise_counter_stock(
    storage: &Arc<BasketStorage>,
    checkout_basket: effect::PubSubValue<Basket>,
) -> Effect<(), BasketProblem, CoffeeShop> {
    let checkout_storage = Arc::clone(storage);
    effect! {
        let storage = Arc::clone(&checkout_storage);
        let after = match checkout_basket.try_clone() {
            Ok(value) => value,
            Err(error) => effect::effect_fail! { error: BasketProblem::Display(PubSubError::Memory(error)), }?,
        };
        let stock = service! {
            env: |cafe: &CoffeeShop| {
                cafe.transactions.reference(Stock { americanos: 4, oat_lattes: 3 })
            },
        }?;
        let stock = match stock {
            Ok(value) => value,
            Err(error) => effect_die! { defect: effect::Defect::new(format!("counter stock: {error:?}")), }?,
        };
        let observed_stock = stock.clone();
        let stock_registry = service! {
            env |cafe: &CoffeeShop| {
                InvalidationRegistry::new_with_memory(&cafe.services.invalidations).map_err(BasketProblem::Invalidation)
            },
        }?;
        let stock_registry = effect::effect_from_result! { once; storage: &*storage, result: stock_registry, }?;
        let stock_key = match key("counter-stock") { Ok(value) => value, Err(error) => effect_die! { defect: error, }?, };
        let policy = TransactionPolicy { max_conflicts: NonZeroUsize::MIN.saturating_add(3) };
        let query_memory = service! { env |cafe: &CoffeeShop| { cafe.services.queries.try_clone() }, }?;
        let query_memory = basket_owner(&storage, query_memory)?;
        let availability = reactive_query! {
            registry: stock_registry, dependencies: [InvalidationKey::from_stable(stock_key)],
            memory: &query_memory,
            evaluate: move || effect_map! {
                program: transaction! { atomically; program: observed_stock.read::<StockProblem>(), policy: policy, },
                map: |stock| (*stock).clone(),
            },
        };
        let availability = availability.map_err(BasketProblem::Query);
        let availability: ReactiveQuery<Stock, TransactionError<StockProblem>, CoffeeShop> = effect::effect_from_result! {
            once; storage: &*storage, result: availability,
        }?;
        let stock_display = service! {
            env: |cafe: &CoffeeShop| {
                Ok::<_, effect::memory::MemoryError>(StockDisplay {
                    storage: effect! { construction; pool: &cafe.services.recipes, on_capacity: ReactiveQueryError::Memory, }?,
                    scopes: cafe.services.query_scopes.try_clone()?,
                    execution: cafe.services.query_execution.try_clone()?,
                })
            },
        }?;
        let stock_display = basket_owner(&storage, stock_display)?;
        let stock_display = Arc::new(stock_display);
        effect_map_error! { program: show_stock(&availability, &stock_display), map: BasketProblem::Query, }?;
        let remaining = effect_map_error! {
            program: transaction! { atomically; program: reserve_stock(stock.clone(), &after), policy: policy, },
            map: BasketProblem::Stock,
        }?;
        let written = writeln!(std::io::stdout().lock(), "Reserved Maya's two drinks together; {} oat-latte portions remain.", remaining.oat_lattes);
        match written { Ok(()) => (), Err(error) => effect_die! { defect: effect::Defect::from_io(error), }?, };
        effect_map_error! { program: show_stock(&availability, &stock_display), map: BasketProblem::Query, }?;
        verify_restock_and_sold_out(stock, policy)?;
    }
}

fn replay_customer_display(
    storage: &Arc<BasketStorage>,
    display_basket: AtomRef<Basket>,
    history: Arc<Vec<effect::PubSubValue<Basket>>>,
) -> Effect<(), BasketProblem, CoffeeShop> {
    let run_storage = Arc::clone(storage);
    effect! {
        let storage = Arc::clone(&run_storage);
        let history = Arc::clone(&history);
        let display_basket = basket_owner(&storage, display_basket.try_clone())?;
        let display: EffectStreamSource<effect::PubSubValue<Basket>, AtomRefError, PubSubError, CoffeeShop> = reactive_bridge! {
            read: move || display_basket.read::<CoffeeShop>(),
            changes: move || basket_history(Arc::clone(&history))
        };
        let latest = effect_map_error! { program: display.read(), map: BasketProblem::Basket, }?;
        let controls = service! {
            env: |cafe: &CoffeeShop| {
                Ok::<_, effect::memory::MemoryError>((
                    effect! { construction; pool: &cafe.services.recipes, on_capacity: PubSubError::Memory, }?,
                    cafe.services.display_execution.try_clone()?,
                    cafe.services.display_output.try_clone()?,
                ))
            },
        }?;
        let (display_storage, display_execution, display_output) = basket_owner(&storage, controls)?;
        let displayed = effect_map_error! {
            program: display.changes().run_collect(&display_storage, &display_execution, &display_output, Some(2)),
            map: BasketProblem::Display,
        }?;
        let written = writeln!(std::io::stdout().lock(), "Customer display replayed {} basket changes; latest is {} drinks.", displayed.len(), latest.americanos + latest.oat_lattes);
        match written { Ok(()) => (), Err(error) => effect_die! { defect: effect::Defect::from_io(error), }?, };
    }
}

/// Follow Maya's actual changes, save before checkout, and restore after clearing.
fn fill_basket(storage: &Arc<BasketStorage>) -> Effect<(), BasketProblem, CoffeeShop> {
    let run_storage = Arc::clone(storage);
    effect! {
        storage: storage.as_ref();
        let storage = Arc::clone(&run_storage);
        let registry = service! {
            env |cafe: &CoffeeShop| {
                let invalidations = InvalidationRegistry::new_with_memory(&cafe.services.invalidations)
                    .map_err(BasketProblem::Invalidation)?;
                AtomRegistry::new_with_memory(invalidations, &cafe.services.registry)
                    .map_err(BasketProblem::Registry)
            },
        }?;
        let registry = effect::effect_from_result! { once; storage: &*storage, result: registry, }?;
        let basket_key = match key("maya-basket") { Ok(value) => value, Err(error) => effect_die! { defect: error, }?, };
        let source_registry = basket_owner(&storage, registry.try_clone())?;
        let source_memory = service! { env |cafe: &CoffeeShop| { cafe.services.basket.try_clone() }, }?;
        let source_memory = basket_owner(&storage, source_memory)?;
        let basket = reactive_source! {
            registry: source_registry, id: AtomId::from_stable(basket_key),
            initial: Basket { customer: "Maya".into(), americanos: 0, oat_lattes: 0 }, memory: &source_memory,
        };
        let basket = effect::effect_from_result! { once; storage: &*storage, result: basket.map_err(BasketProblem::Basket), }?;
        let total_key = match key("maya-basket-total") { Ok(value) => value, Err(error) => effect_die! { defect: error, }?, };
        let total_registry = basket_owner(&storage, registry.try_clone())?;
        let total_basket = basket_owner(&storage, basket.try_clone())?;
        let total_memory = service! { env |cafe: &CoffeeShop| { cafe.services.total.try_clone() }, }?;
        let total_memory = basket_owner(&storage, total_memory)?;
        let total = reactive_derived! {
            registry: total_registry, id: AtomId::from_stable(total_key), memory: &total_memory,
            evaluate: move |context| total_for(&context, &total_basket)
        };
        let total = effect::effect_from_result! { once; storage: &*storage, result: total.map_err(BasketProblem::View), }?;
        let selected = basket_owner(&storage, basket.try_clone())?;
        let label_key = match key("maya-basket-label") { Ok(value) => value, Err(error) => effect_die! { defect: error, }?, };
        let label_registry = basket_owner(&storage, registry.try_clone())?;
        let label_memory = service! { env |cafe: &CoffeeShop| { cafe.services.label.try_clone() }, }?;
        let label_memory = basket_owner(&storage, label_memory)?;
        let label = reactive_derived! {
            registry: label_registry, id: AtomId::from_stable(label_key), memory: &label_memory,
            evaluate: move |context: AtomReadContext| effect_map! { program: context.read::<Basket, CoffeeShop>(&selected), map: |basket| format!("{}'s coffee basket", basket.customer), }
        };
        let label = effect::effect_from_result! { once; storage: &*storage, result: label.map_err(BasketProblem::Label), }?;
        effect_map_error! { program: basket.set::<CoffeeShop>(Basket { customer: "Maya".into(), americanos: 1, oat_lattes: 2 }), map: BasketProblem::Basket, }?;
        let display_total = basket_owner(&storage, total.try_clone())?;
        effect_map_error! { program: show_basket(display_total), map: BasketProblem::View, }?;
        let before = effect_map_error! { program: basket.read::<CoffeeShop>(), map: BasketProblem::Basket, }?;
        let written = writeln!(std::io::stdout().lock(), "Maya removes one oat latte before checkout.");
        match written { Ok(()) => (), Err(error) => effect_die! { defect: effect::Defect::from_io(error), }?, };
        effect_map_error! { program: basket.set::<CoffeeShop>(Basket { customer: "Maya".into(), americanos: 1, oat_lattes: 1 }), map: BasketProblem::Basket, }?;
        let display_total = basket_owner(&storage, total.try_clone())?;
        effect_map_error! { program: show_basket(display_total), map: BasketProblem::View, }?;
        effect_map_error! { program: label.refresh(), map: BasketProblem::Label, }?;
        let label_state = effect_map_error! { program: label.read(), map: BasketProblem::Label, }?;
        let text = label_state.current_success().ok_or_else(|| effect::Defect::new("basket label"))
            .and_then(|snapshot| snapshot.with(|label| format!("Customer display: {label}")));
        let text = match text { Ok(text) => text, Err(error) => effect_die! { defect: error, }?, };
        let written = writeln!(std::io::stdout().lock(), "{text}");
        match written { Ok(()) => (), Err(error) => effect_die! { defect: effect::Defect::from_io(error), }?, };
        let after = effect_map_error! { program: basket.read::<CoffeeShop>(), map: BasketProblem::Basket, }?;
        let basket_version = match RecordVersion::new("coffee-basket-v1") { Ok(value) => value, Err(error) => effect_die! { defect: effect::Defect::new(format!("basket version: {error:?}")), }?, };
        let basket_codec = match schema! { struct Basket { customer: json_string(), americanos: json_i64(), oat_lattes: json_i64() } policy: parse_policy() } { Ok(value) => value, Err(error) => effect_die! { defect: effect::Defect::new(format!("basket schema: {error:?}")), }?, };
        let saved_registry = basket_owner(&storage, registry.try_clone())?;
        let saved_basket = basket_owner(&storage, basket.try_clone())?;
        let saved: HydrationSet<CoffeeShop> = match hydration! {
            registry: saved_registry, limits: limits(), bindings: [saved_basket => HydrationSchema::new(
                basket.id().clone(), basket_version,
                basket_codec, limits())]
        } { Ok(value) => value, Err(error) => effect_die! { defect: effect::Defect::new(format!("saved basket binding: {error:?}")), }?, };
        let snapshot = effect_map_error! { program: saved.export_all(), map: BasketProblem::Saved, }?;
        let checkout_basket = match after.try_clone() {
            Ok(value) => value,
            Err(error) => effect::effect_fail! { error: BasketProblem::Display(PubSubError::Memory(error)), }?,
        };
        exercise_counter_stock(&storage, checkout_basket)?;
        let display_basket = basket_owner(&storage, basket.try_clone())?;
        replay_customer_display(&storage, display_basket, Arc::new(vec![before, after]))?;
        effect_map_error! { program: basket.set::<CoffeeShop>(Basket { customer: "Maya".into(), americanos: 0, oat_lattes: 0 }), map: BasketProblem::Basket, }?;
        effect_map_error! { program: saved.import_all(snapshot, HydrationConflictPolicy::ForceMonotonic), map: BasketProblem::Saved, }?;
        let written = writeln!(std::io::stdout().lock(), "Maya reopens the saved basket:");
        match written { Ok(()) => (), Err(error) => effect_die! { defect: effect::Defect::from_io(error), }?, };
        let display_total = basket_owner(&storage, total.try_clone())?;
        effect_map_error! { program: show_basket(display_total), map: BasketProblem::View, }?;
        effect_map_error! { program: label.dispose(PubSubShutdown::Discard), map: BasketProblem::Label, }?;
        effect_map_error! { program: total.dispose(PubSubShutdown::Discard), map: BasketProblem::View, }?;
    }
}
#[derive(Debug)]
struct StartupInvalidationError(InvalidationError);
impl std::fmt::Display for StartupInvalidationError {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        std::fmt::Debug::fmt(&self.0, formatter)
    }
}
impl std::error::Error for StartupInvalidationError {}
/// One operation per model runs at a time in this finite visit. Separate typed
/// scope rows retain permit cleanup and notification settlement independently.
fn model_execution<E: Send + 'static>(
    memory: &effect::memory::PreparedMemory<'static>,
    frames: &RunFrames,
    layout: std::alloc::Layout,
) -> Result<effect::PreparedScopedExecution<E>, effect::memory::MemoryError> {
    let scopes = model_scopes(memory, layout)?;
    effect_scope! { prepare_execution; scopes: &scopes, frames: frames, }
}

fn model_scopes<E: Send + 'static>(
    memory: &effect::memory::PreparedMemory<'static>,
    layout: std::alloc::Layout,
) -> Result<effect::PreparedScopePool<E>, effect::memory::MemoryError> {
    let cleanup = effect::PreparedCleanupConfig::new(
        effect::PreparedCleanupPool::<E>::prepare(memory, CONTROLS, 4, 2)?,
        memory.frames(
            CONTROLS,
            4,
            effect::PreparedCleanupPool::<E>::frame_layout(),
        )?,
    );
    effect_scope! {
        prepare_pool;
        memory: memory, metadata: CONTROLS, scopes: 2,
        limits: effect::PreparedScopeLimits { finalizers: 4, segments: 4 },
        callbacks: memory.frames(CONTROLS, 8, layout)?, cleanup: cleanup,
    }
}
struct PreparedBacking {
    prepared: effect::memory::PreparedMemory<'static>,
    recipes: FramePool<'static>,
    frames: RunFrames,
    layout: std::alloc::Layout,
}

fn prepare_backing() -> Result<PreparedBacking, Box<dyn std::error::Error>> {
    // Explicit engineering capacities for this finite story; runtime accounting
    // below must establish fit before these are treated as workload guarantees.
    // Refusal diagnostics showed 126/128 work frames active, with only 3 recipe
    // frames active. Fund the interpreter batch demand within the same total.
    // Keep the verified cell counts. The selected source-write future needs
    // 8336 bytes, so runtime cells use 16 KiB while recipes remain 8 KiB.
    // Seven MiB is payload alone; eight MiB also funds pool/header padding.
    // Residual process demand was below 50 KiB in the verified finite story.
    let recipe_bytes = 8 * 1024 * 1024;
    let process_bytes = 4 * 1024 * 1024;
    let metadata_bytes = 64 * 1024;
    let control_bytes = BACKING_BYTES - recipe_bytes - process_bytes - metadata_bytes;
    let configuration = MemoryConfiguration::new(
        Bytes::new(BACKING_BYTES),
        [
            Partition {
                id: METADATA,
                capacity: Bytes::new(metadata_bytes),
            },
            Partition {
                id: RECIPES,
                capacity: Bytes::new(recipe_bytes),
            },
            Partition {
                id: CONTROLS,
                capacity: Bytes::new(control_bytes),
            },
            Partition {
                id: PROCESS,
                capacity: Bytes::new(process_bytes),
            },
        ],
    )?
    .metadata(METADATA)?
    .alignment(64)?
    .policy(MemoryPolicy::BoundedAllocation);
    // SAFETY: main exclusively borrows these static bytes once, and no code
    // accesses or reuses them after preparation, including after R is dropped.
    let backing = unsafe {
        std::slice::from_raw_parts_mut(
            std::ptr::addr_of_mut!(BACKING).cast::<std::mem::MaybeUninit<u8>>(),
            BACKING_BYTES,
        )
    };
    let prepared = configuration.prepare_borrowed(backing)?;
    let layout = std::alloc::Layout::from_size_align(8192, 64)?;
    let runtime_layout = std::alloc::Layout::from_size_align(16384, 64)?;
    let recipes = prepared.frames(RECIPES, 256, layout)?;
    let work = prepared.frames(RECIPES, 256, runtime_layout)?;
    let cleanup = prepared.frames(RECIPES, 64, runtime_layout)?;
    let frames = RunFrames::new(work, cleanup)?.with_cancellation(&prepared, METADATA, 16, 16)?;
    Ok(PreparedBacking {
        prepared,
        recipes,
        frames,
        layout,
    })
}

struct PreparedReactivityCore {
    invalidations: InvalidationMemory,
    registry: AtomRegistryMemory,
    source_cleanup: effect::PreparedCleanupConfig<PubSubError>,
    source_values: effect::SubscriptionRefMemory<Basket>,
    source_mutation: effect::SemaphoreMemory,
    model_limits: effect::SubscriptionRefMemoryCapacity,
}

const fn model_subscription_limits() -> effect::SubscriptionRefMemoryCapacity {
    effect::SubscriptionRefMemoryCapacity {
        instances: 1,
        hub: effect::PubSubMemoryCapacity {
            subscriptions: 8,
            publication_waiters: 8,
            take_waiters_per_subscription: 2,
        },
        publications: effect::PubSubPublicationCapacity {
            publishers: 8,
            subscribers: 8,
            retained_values: 32,
        },
        shutdown: effect::PubSubShutdownCapacity {
            operations: 4,
            subscribers: 8,
            retired_values: 64,
        },
    }
}

const fn invalidation_limits() -> InvalidationMemoryCapacity {
    let model = model_subscription_limits();
    InvalidationMemoryCapacity {
        instances: 2,
        keys: 8,
        keys_per_batch: 8,
        batches: 32,
        pending_writes: 8,
        order_waiters: 8,
        hub: model.hub,
        publications: model.publications,
        shutdown: model.shutdown,
    }
}

fn prepare_reactivity_core(
    prepared: &effect::memory::PreparedMemory<'static>,
    recipes: &FramePool<'static>,
) -> Result<PreparedReactivityCore, Box<dyn std::error::Error>> {
    let cleanup_pool =
        effect::PreparedCleanupPool::<InvalidationError>::prepare(prepared, CONTROLS, 16, 4)?;
    let cleanup_frames = prepared.frames(
        CONTROLS,
        16,
        effect::PreparedCleanupPool::<InvalidationError>::frame_layout(),
    )?;
    let invalidation_cleanup = effect::PreparedCleanupConfig::new(cleanup_pool, cleanup_frames);
    let invalidations = InvalidationMemory::prepare(
        prepared,
        CONTROLS,
        basket_updates(),
        invalidation_limits(),
        recipes,
        &invalidation_cleanup,
    )
    .map_err(StartupInvalidationError)?;
    let registry = AtomRegistryMemory::prepare(
        prepared,
        CONTROLS,
        AtomRegistryMemoryCapacity {
            instances: 1,
            atoms: 3,
            members_per_set: 3,
            sets_per_instance: 32,
        },
        recipes,
    )?;
    let source_cleanup_pool =
        effect::PreparedCleanupPool::<PubSubError>::prepare(prepared, CONTROLS, 16, 4)?;
    let source_cleanup_frames = prepared.frames(
        CONTROLS,
        16,
        effect::PreparedCleanupPool::<PubSubError>::frame_layout(),
    )?;
    let source_cleanup =
        effect::PreparedCleanupConfig::new(source_cleanup_pool, source_cleanup_frames);
    let model_limits = model_subscription_limits();
    let source_values = effect::SubscriptionRefMemory::prepare(
        prepared,
        CONTROLS,
        basket_updates().capacity,
        PubSubOverflow::Backpressure,
        model_limits,
        recipes,
        &source_cleanup,
    )?;
    let source_mutation =
        effect::SemaphoreMemory::prepare(prepared, CONTROLS, NonZeroUsize::MIN, 8, 1, recipes)?;
    Ok(PreparedReactivityCore {
        invalidations,
        registry,
        source_cleanup,
        source_values,
        source_mutation,
        model_limits,
    })
}

struct PreparedQuerySupport {
    query_scopes: effect::PreparedScopePool<ReactiveQueryError>,
    query_execution: effect::PreparedScopedExecution<ReactiveQueryError>,
    display_execution: effect::PreparedScopedExecution<PubSubError>,
    display_output: effect::PreparedChunkPool<effect::PubSubValue<Basket>>,
    queries: ReactiveQueryMemory<Stock, TransactionError<StockProblem>>,
}

fn prepare_query_support(
    prepared: &effect::memory::PreparedMemory<'static>,
    frames: &RunFrames,
    recipes: &FramePool<'static>,
    layout: std::alloc::Layout,
) -> Result<PreparedQuerySupport, effect::memory::MemoryError> {
    let query_scopes = model_scopes::<ReactiveQueryError>(prepared, layout)?;
    let query_execution =
        effect_scope! { prepare_execution; scopes: &query_scopes, frames: frames, }?;
    let display_execution = model_execution::<PubSubError>(prepared, frames, layout)?;
    let display_output = effect::PreparedChunkPool::prepare(
        prepared,
        CONTROLS,
        NonZeroUsize::MIN,
        NonZeroUsize::MIN.saturating_add(1),
    )?;
    let query_cleanup = effect::PreparedCleanupConfig::new(
        effect::PreparedCleanupPool::<ReactiveQueryError>::prepare(prepared, CONTROLS, 4, 2)?,
        prepared.frames(
            CONTROLS,
            4,
            effect::PreparedCleanupPool::<ReactiveQueryError>::frame_layout(),
        )?,
    );
    let queries = ReactiveQueryMemory::prepare(
        prepared,
        CONTROLS,
        ReactiveQueryMemoryCapacity {
            queries: 1,
            keys_per_query: 1,
            readers: 1,
            results: 4,
            errors: 4,
            cleanup_outcomes: 2,
            cleanup_entries: 2,
            evaluator_layout: layout,
        },
        recipes,
        &query_cleanup,
        &query_execution,
    )?;
    Ok(PreparedQuerySupport {
        query_scopes,
        query_execution,
        display_execution,
        display_output,
        queries,
    })
}

fn build_cafe(
    backing: PreparedBacking,
    core: PreparedReactivityCore,
) -> Result<Arc<CoffeeShop>, Box<dyn std::error::Error>> {
    let PreparedBacking {
        prepared,
        recipes,
        frames,
        layout,
    } = backing;
    let query_support = prepare_query_support(&prepared, &frames, &recipes, layout)?;
    let total_status = effect::SubscriptionRefMemory::<
        AsyncResult<BasketTotal, AtomError<BasketReadProblem>>,
    >::prepare(
        &prepared,
        CONTROLS,
        basket_updates().capacity,
        PubSubOverflow::Backpressure,
        core.model_limits,
        &recipes,
        &core.source_cleanup,
    )?;
    let label_status =
        effect::SubscriptionRefMemory::<AsyncResult<String, AtomError<AtomRefError>>>::prepare(
            &prepared,
            CONTROLS,
            basket_updates().capacity,
            PubSubOverflow::Backpressure,
            core.model_limits,
            &recipes,
            &core.source_cleanup,
        )?;
    let derived_commits =
        effect::SemaphoreMemory::prepare(&prepared, CONTROLS, NonZeroUsize::MIN, 8, 2, &recipes)?;
    let derived_evaluators = prepared.frames(CONTROLS, 2, layout)?;
    let source_execution = model_execution::<AtomRefError>(&prepared, &frames, layout)?;
    let total_execution =
        model_execution::<AtomError<BasketReadProblem>>(&prepared, &frames, layout)?;
    let label_execution = model_execution::<AtomError<AtomRefError>>(&prepared, &frames, layout)?;
    let activation = Arc::new(effect::cluster! {
        memory: &prepared, region: CONTROLS, store_capacity: cafe_support::activation_capacity(),
    }?);
    let memory = prepared.seal();
    GLOBAL.activate(&memory, PROCESS)?;
    let allocator = GLOBAL
        .active_region_allocator()
        .ok_or(effect::memory::MemoryError::MissingRuntimeStorage)?;
    let basket = AtomRefMemory::new(
        &core.source_values,
        &core.source_mutation,
        &recipes,
        allocator,
        &source_execution,
    )?;
    let total = AtomMemory::new(
        &total_status,
        &derived_commits,
        &derived_evaluators,
        &recipes,
        allocator,
        1,
        &total_execution,
    )?;
    let label = AtomMemory::new(
        &label_status,
        &derived_commits,
        &derived_evaluators,
        &recipes,
        allocator,
        1,
        &label_execution,
    )?;
    Ok(Cafe::open(
        ShopMemory {
            memory,
            recipes,
            frames,
            registry: core.registry,
            invalidations: core.invalidations,
            basket,
            queries: query_support.queries,
            query_scopes: query_support.query_scopes,
            query_execution: query_support.query_execution,
            display_execution: query_support.display_execution,
            display_output: query_support.display_output,
            total,
            label,
        },
        NonZeroUsize::MIN.saturating_add(15),
        NonZeroUsize::MIN.saturating_add(3),
        activation,
    )?)
}

/// Select local providers and execute the complete customer visit once.
fn main() -> Result<(), Box<dyn std::error::Error>> {
    let backing = prepare_backing()?;
    let core = prepare_reactivity_core(&backing.prepared, &backing.recipes)?;
    let cafe = build_cafe(backing, core)?;
    let construction = Arc::new(effect! {
        construction; environment: &*cafe,
        select: |cafe| &cafe.services.recipes, on_capacity: BasketProblem::Memory,
    }?);
    let program = fill_basket(&construction);
    let outcome = futures_executor::block_on(effect! {
        run_with_frames; program: program, environment: Arc::clone(&cafe), frames: cafe.services.frames.try_clone()?,
    });
    writeln!(
        std::io::stderr().lock(),
        "basket recipe frames: active {} capacity {} layout {:?}",
        cafe.services.recipes.active(),
        cafe.services.recipes.capacity(),
        cafe.services.recipes.layout()
    )?;
    writeln!(
        std::io::stderr().lock(),
        "basket program memory: reactivity {:?}; recipes {:?}; process {:?}; global {:?}",
        cafe.services.memory.usage(CONTROLS),
        cafe.services.memory.usage(RECIPES),
        cafe.services.memory.usage(PROCESS),
        GLOBAL.usage()
    )?;
    match outcome {
        Exit::Success(()) => (),
        exit @ (Exit::Fail(_) | Exit::Die(_) | Exit::Interrupted | Exit::FinalizationFailed(_)) => {
            return Err(format!("Maya's basket failed: {exit:?}").into());
        }
    }
    cafe.base
        .finish()
        .map_err(|error| error.message().to_owned())?;
    Ok(())
}
