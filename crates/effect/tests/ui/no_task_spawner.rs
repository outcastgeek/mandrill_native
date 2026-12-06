use effect::{Effect, Scope};
fn check(storage: &effect::EffectConstruction<(), ()>, execution: &effect::PreparedScopedExecution<()>) {
    let _: Effect<_, (), ()> = Scope::scoped(storage, execution, |scope| scope.fork(Effect::sync(|| ())));
}

fn main() {
    let _: fn(&effect::EffectConstruction<(), ()>, &effect::PreparedScopedExecution<()>) = check;
}
