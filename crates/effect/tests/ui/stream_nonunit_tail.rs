//! Stream bodies complete with unit rather than a success payload.
use effect::{EffectConstruction, Stream, StreamBodyMemory, stream};
/// Values are emitted through yield and cannot be hidden in the completion tail.
fn check(storage: &EffectConstruction<(), ()>, memory: &StreamBodyMemory<i64, ()>) {
    let _: Stream<i64, (), ()> = stream! {
        body; storage: storage, memory: memory,
        body: { yield 1i64; 2i64 },
    };
}
fn main() {
    let _: fn(&EffectConstruction<(), ()>, &StreamBodyMemory<i64, ()>) = check;
}
