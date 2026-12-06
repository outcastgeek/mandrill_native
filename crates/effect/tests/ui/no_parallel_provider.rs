use effect::Effect;
use std::num::NonZeroUsize;
fn check(storage: &effect::EffectConstruction<(), ()>, execution: &effect::PreparedScopedExecution<()>) {
    let _ = Effect::<usize, (), ()>::all_concurrent(storage, execution, NonZeroUsize::MIN, Vec::new());
}

fn main() {
    let _: fn(&effect::EffectConstruction<(), ()>, &effect::PreparedScopedExecution<()>) = check;
}
