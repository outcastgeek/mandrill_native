use effect::codec;
fn main() {
    let _: effect::PureCodec<usize, usize> = codec! {
        pure; decode |n: &usize| { Ok(*n) }, decode |n: &usize| { Ok(*n) },
        encode |n: &usize| { Ok(*n) },
    };
}
