use effect::{Effect, effect};
fn check(storage: &effect::EffectConstruction<(), ()>, scopes: &effect::PreparedScopePool<()>) {
    let _program: Effect<usize, ()> = effect! {
        storage: storage; scopes: scopes;
        let mut value = 0;
        if true { let delta = Effect::succeed(1)?; value += delta; }
        value
    };
}

fn main() {
    let _: fn(&effect::EffectConstruction<(), ()>, &effect::PreparedScopePool<()>) = check;
}
