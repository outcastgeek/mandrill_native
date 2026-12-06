use effect::effect_future;
fn main() {
    let _: effect::Effect<usize, ()> = effect_future! {
        body |one, two| { async { 1usize } },
    };
}
