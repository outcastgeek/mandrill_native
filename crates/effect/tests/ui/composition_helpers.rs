//! Compatible helpers compose without cloning payloads.

use effect::cluster::EntityResourcePlan;
use effect::reactivity::AtomProgram;
use effect::{Effect, Stream, effect, service, stream};
use effect::{atom, entity_resource};
use std::cell::Cell;
/// A sendable payload with neither Clone nor Sync.
struct Owned(
    /// Interior-mutable data transferred through each typed bind.
    Cell<i64>,
);
/// Produce one fresh owned payload per evaluation.
fn helper<R: Send + Sync + 'static>() -> Effect<Owned, (), R> {
    Effect::sync(|| Owned(Cell::new(3)))
}
/// Type-check shared helper admission while retaining the caller's environment.
fn check(storage: &effect::EffectConstruction<(), ()>, memory: &effect::StreamBodyMemory<i64, ()>, scopes: &effect::PreparedScopePool<()>) {
    let _: Effect<i64, (), ()> =
        service! {storage: storage, scopes: scopes, select:|_:&()|2i64,run |selected|{let value=helper()?;value.0.get()+*selected}};
    let _: Stream<i64, (), ()> = stream! {body; storage: storage, memory: memory, body: {let prefix={yield 0i64;1i64};yield prefix;let value=helper()?;yield value.0.get();yield_from!(Stream::from_iterable(||[4].into_iter()));},};
    let _: AtomProgram<i64, (), ()> = atom! {storage: storage; scopes: scopes; let value=helper()?;value.0.get()};
    let _: EntityResourcePlan<i64, (), ()> = entity_resource! {let value=helper()?;value.0.get()};
    let _: Effect<i64, (), ()> =
        effect! {let value=helper()?;match value.0.get(){v if v>0=>v,_=>0}};
}

fn main() { let _: fn(&effect::EffectConstruction<(), ()>, &effect::StreamBodyMemory<i64, ()>, &effect::PreparedScopePool<()>) = check; }
