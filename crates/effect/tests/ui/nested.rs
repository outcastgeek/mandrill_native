use effect::{Effect, effect};
fn check(storage: &effect::EffectConstruction<(), ()>, scopes: &effect::PreparedScopePool<()>) { let _: Effect<usize, ()> = effect! { storage: storage; scopes: scopes; 1 + Effect::succeed(2)? }; }

fn main() {
    let _: fn(&effect::EffectConstruction<(), ()>, &effect::PreparedScopePool<()>) = check;
}
