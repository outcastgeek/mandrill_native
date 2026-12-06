//! Clock descriptions require caller-selected construction storage.
use effect::{effect, Effect};
fn main() {
    let _: Effect<std::time::Duration, (), ()> = effect! { clock_now; };
}
