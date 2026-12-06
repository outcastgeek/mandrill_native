use effect::{Effect, effect};
fn check(storage: &effect::EffectConstruction<(), ()>, scopes: &effect::PreparedScopePool<()>) {
    let _program: Effect<usize, ()> = effect! {
        storage: storage; scopes: scopes;
        let value = if true { let value = Effect::succeed(1)?; return value; } else { 0 };
        value + 1
    };
}

fn main() {
    let _: fn(&effect::EffectConstruction<(), ()>, &effect::PreparedScopePool<()>) = check;
}
