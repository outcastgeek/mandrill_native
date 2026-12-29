//! Maya reads the menu and compares dairy-free choices with their actual prices.
//!
//! Run: `cargo +1.100.0 run -p effect --example browse_cafe_menu`.
//! Input: an open board with americano 325, oat latte 475, cappuccino 450 cents.
//! Output: all three priced choices, with cappuccino identified as unsuitable for Maya.
//! A lazy stream supplies choices; the selected price board supplies each price.
//! The visit admits cache keys and prices into a region prepared at startup.

#[path = "support/program_memory.rs"]
mod program_memory;

use effect::{effect, effect_die, effect_map_error, effect_sync, memory};
pub mod cafe_support;
use cafe_support::Cafe;
use std::num::NonZeroUsize;
/// Menu choices and price-board data used by the browsing and update recipes.
pub mod menu;
use effect::memory::{Bytes, RegionId};
use effect::{
    CacheAdmission, CacheCapacity, CacheConfig, CacheOptions, CacheTtl, Effect, Exit,
    PreparedCacheCapacity, PreparedCacheRefusals, PreparedCacheStorage, Scope, SharedValue, Stream,
    cache, effect_scope, service, span, stream,
};
use menu::{Drink, MenuBoard, MenuProblem};
use std::{
    collections::BTreeMap,
    io::Write,
    sync::{Arc, atomic::AtomicI64},
};

/// Pull the menu once and print the dietary information beside each selected price.
fn browse_menu(
    storage: PreparedCacheStorage<Drink, i64, MenuProblem>,
    refusals: PreparedCacheRefusals<MenuProblem>,
    control: &Arc<program_memory::ScopedExecution<CoffeeShop, SharedValue<MenuProblem>>>,
    collect: Arc<program_memory::ScopedExecution<CoffeeShop, MenuProblem>>,
    drinks: Arc<effect::PreparedChunkPool<Drink>>,
) -> Effect<(), SharedValue<MenuProblem>, CoffeeShop> {
    let storage = effect_sync! { once; body: move || storage, };
    let body_control = Arc::clone(control);
    effect_scope! {
        storage: &control.storage, execution: &control.execution,
        body: move |scope: Scope<SharedValue<MenuProblem>>| {
            let storage = storage.clone();
            let refusals = refusals.clone();
            let collect = Arc::clone(&collect);
            let drinks = Arc::clone(&drinks);
            let body_control = Arc::clone(&body_control);
            let shared_scope = Arc::new(scope);
            effect! {
                storage: &body_control.storage;
                scopes: &body_control.scopes;
                let shared_scope = Arc::clone(&shared_scope);
                let collect = Arc::clone(&collect);
                let drinks = Arc::clone(&drinks);
                let storage = storage.clone();
                let refusals = refusals.clone();
                let scope = match shared_scope.try_clone() {
                    Ok(scope) => scope,
                    Err(error) => {
                        effect_die! {
                            defect: effect::Defect::new(format!("clone menu scope: {error:?}")),
                        }?
                    }
                };
                let storage = storage?;
                let prices = cache! {
                    scope: scope, config: CacheConfig {
                        equal: Arc::new(|a: &Drink, b| a == b), ttl: None,
                        capacity: CacheCapacity::Bounded(NonZeroUsize::MIN.saturating_add(2)), cache_failure: Arc::new(|_| false) },
                    options: CacheOptions {
                        ttl: CacheTtl::Fixed(None), admission: CacheAdmission::Bounded {
                        maximum: NonZeroUsize::MIN.saturating_add(3), capacity_error: Arc::new(|| MenuProblem::Busy) } },
                    memory: storage, refusals: refusals,
                    load: |drink: &Drink| menu_price(drink.clone()),
                }?;
                let drinks = effect_map_error! {
                    program: menu_choices().run_collect(&collect.storage, &collect.execution, &drinks, Some(3)),
                    map: SharedValue::new,
                }?;
                let prices = Arc::new(prices);
                let written = writeln!(std::io::stdout().lock(), "Maya reads today's menu:");
                match written { Ok(()) => (), Err(error) => effect_die! { defect: effect::Defect::from_io(error), }?, }
                for drink in drinks {
                    let loop_prices = Arc::clone(&prices);
                    let label = drink.label();
                    let contains_dairy = drink == Drink::Cappuccino;
                    let cents = span! {
                        name: "read-menu-price", annotations: BTreeMap::from([(Arc::from("customer"), Arc::from("Maya"))]),
                        body { let drink = drink.clone(); span! { name: "menu-board", effect: loop_prices.get(drink) }? }
                    }?;
                    let cents = match cents.with(|cents| *cents) { Ok(value) => value, Err(error) => effect_die! { defect: effect::Defect::new(format!("visit-owned price: {error:?}")), }?, };
                    let written = writeln!(std::io::stdout().lock(), "  {label}: ${}.{:02}", cents / 100, cents % 100);
                    match written { Ok(()) => (), Err(error) => effect_die! { defect: effect::Defect::from_io(error), }?, }
                    if contains_dairy {
                        let written = writeln!(std::io::stdout().lock(), "    Maya skips dairy today.");
                        match written { Ok(()) => (), Err(error) => effect_die! { defect: effect::Defect::from_io(error), }?, }
                    }
                }
                let retained = prices.try_get(Drink::OatLatte)?;
                let selected = if let Some(value) = retained {
                    value
                } else {
                    prices.get(Drink::OatLatte)?
                };
                let selected_cents = match selected.with(|cents| *cents) { Ok(value) => value, Err(error) => effect_die! { defect: effect::Defect::new(format!("retained menu price: {error:?}")), }?, };
                let written = writeln!(std::io::stdout().lock(), "Maya confirms her oat-latte choice at {selected_cents} cents from the same visit menu.");
                match written { Ok(()) => (), Err(error) => effect_die! { defect: effect::Defect::from_io(error), }?, }
                prices.invalidate(Drink::OatLatte)?;
            }
        },
    }
}
/// Type alias makes the application-defined menu service explicit in R.
type CoffeeShop = Cafe<MenuBoard>;
/// Extracted business helper selects this café's `MenuBoard` at execution time.
fn menu_price(drink: Drink) -> Effect<i64, MenuProblem, CoffeeShop> {
    let price = service! { env: move |cafe: &CoffeeShop| cafe.services.price(&drink), };
    effect! {
        bind; program: price,
        body: |price| effect::effect_from_result! { once; result: price, },
    }
}
/// Supply the advertised choices in board order when the customer pulls them.
fn menu_choices() -> Stream<Drink, MenuProblem, CoffeeShop> {
    stream! {iterable: || [Drink::Americano,Drink::Cappuccino,Drink::OatLatte].into_iter(),}
}
/// Select local providers and execute the customer's menu visit.
fn main() -> Result<(), Box<dyn std::error::Error>> {
    let backing = program_memory::initialize(64 * 1024 * 1024)?;
    let capacity = PreparedCacheCapacity {
        retention: CacheCapacity::Bounded(NonZeroUsize::MIN.saturating_add(2)),
        active: NonZeroUsize::MIN.saturating_add(3),
        lookups: NonZeroUsize::MIN.saturating_add(3),
        diagnostics: NonZeroUsize::MIN.saturating_add(3),
        observers: NonZeroUsize::MIN.saturating_add(3),
        keys: NonZeroUsize::MIN.saturating_add(7),
        entries: NonZeroUsize::MIN.saturating_add(7),
        values: NonZeroUsize::MIN.saturating_add(7),
        errors: NonZeroUsize::MIN.saturating_add(19),
        cleanup_outcomes: NonZeroUsize::MIN.saturating_add(11),
        maintenance_outcomes: NonZeroUsize::MIN.saturating_add(1),
        cleanup_entries: 2,
    };
    let prices = PreparedCacheStorage::<Drink, i64, MenuProblem>::storage_bytes(capacity)?
        .checked_add(SharedValue::<MenuProblem>::prepared_storage_bytes()?)?
        .checked_add(Bytes::new(16 * 1024))?;
    let prices = prices
        .checked_add(cafe_support::activation_capacity().storage_bytes()?)?
        .checked_add(Bytes::new(16 * 1024))?;
    let total = prices.checked_add(Bytes::new(64 * 1024))?;
    let memory = memory! {
        total: total,
        mode: prepared,
        metadata: metadata,
        partition metadata: 32 KiB,
        partition prices: prices,
    }?
    .prepare_in(backing)?;
    let cache = PreparedCacheStorage::prepare(&memory, RegionId::named("prices"), capacity)?;
    let busy = SharedValue::prepare_region(&memory, RegionId::named("prices"), MenuProblem::Busy)?;
    let active_busy = busy.try_clone()?;
    let refusals = PreparedCacheRefusals::new(
        move |_reason| {
            busy.try_clone()
                .unwrap_or_else(|_| SharedValue::new(MenuProblem::Busy))
        },
        move || {
            active_busy
                .try_clone()
                .unwrap_or_else(|_| SharedValue::new(MenuProblem::Busy))
        },
    );
    let activation = std::sync::Arc::new(effect::cluster! {
        memory: &memory,
        region: RegionId::named("prices"),
        store_capacity: cafe_support::activation_capacity(),
    }?);
    let drinks = Arc::new(effect::PreparedChunkPool::prepare(
        &memory,
        RegionId::named("prices"),
        NonZeroUsize::MIN,
        NonZeroUsize::MIN.saturating_add(2),
    )?);
    let collect = Arc::new(program_memory::scoped(backing, "menu-stream", |_| {
        MenuProblem::Busy
    })?);
    let _memory = memory.seal();
    let cafe = Cafe::open(
        MenuBoard {
            open: true,
            oat_latte_cents: AtomicI64::new(475),
        },
        NonZeroUsize::MIN.saturating_add(15),
        NonZeroUsize::MIN.saturating_add(3),
        activation,
    )?;
    let control = Arc::new(program_memory::scoped(backing, "browse-menu", |_| {
        SharedValue::new(MenuProblem::Busy)
    })?);
    let program = browse_menu(cache, refusals, &control, collect, drinks);
    let result = futures_executor::block_on(
        program.run_with_frames(cafe.clone(), control.frames.try_clone()?),
    );
    cafe.base
        .finish()
        .map_err(|error| error.message().to_owned())?;
    match result {
        Exit::Success(()) => (),
        other
        @ (Exit::Fail(_) | Exit::Die(_) | Exit::Interrupted | Exit::FinalizationFailed(_)) => {
            return Err(format!("menu visit failed: {other:?}").into());
        }
    }
    Ok(())
}
