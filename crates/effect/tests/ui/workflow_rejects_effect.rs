use effect::workflow::Durable;
use effect::{Effect, workflow};

fn main() {
    let _: Durable<usize, (), ()> = workflow! {
        let value = Effect::<usize, ()>::sync(|| 1)?;
        value
    };
}
