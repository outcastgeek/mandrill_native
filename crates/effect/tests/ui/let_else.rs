use effect::{Effect, effect};

fn check(storage: &effect::EffectConstruction<(), ()>, scopes: &effect::PreparedScopePool<()>) {
    let _program: Effect<usize, ()> = effect! {
        storage: storage; scopes: scopes;
        let Some(value) = Some(7) else { return 0; };
        value
    };
}

fn main() {
    let _: fn(&effect::EffectConstruction<(), ()>, &effect::PreparedScopePool<()>) = check;
}
