use effect::{Effect, EffectConstruction, effect};

fn sleep_without_clock(storage: &EffectConstruction<(), ()>) {
    let _: Effect<(), (), ()> = effect! { sleep; storage: storage, duration: std::time::Duration::ZERO, };
}

fn main() {}
