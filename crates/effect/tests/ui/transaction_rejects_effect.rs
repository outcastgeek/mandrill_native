use effect::transactional::Transaction;
use effect::{Effect, transaction};

fn main() {
    let _: Transaction<usize, ()> = transaction! {
        let value = Effect::<usize, ()>::sync(|| 1)?;
        value
    };
}
