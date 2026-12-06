use std::time::Duration;

fn emit(bits: u64) {
    match Duration::try_from_secs_f64(f64::from_bits(bits)) {
        Ok(d) => println!("{bits} {} {}", d.as_secs(), d.subsec_nanos()),
        Err(_) => println!("{bits} invalid"),
    }
}

fn main() {
    for bits in [0, 1, 0x8000000000000000, 0xbff0000000000000,
        0x7ff0000000000000, 0x7ff8000000000000, 0x3f50000000000000,
        0x3f68000000000000, 0x3ff0040000000000, 0x3ff00c0000000000,
        0x43efffffffffffff, 0x43f0000000000000,
        0x3fefffffffbb34fd, 0x3fefffffffbb7b5b] {
        emit(bits);
    }
    let mut bits: u64 = 0x123456789abcdef0;
    for _ in 0..2048 {
        bits = bits.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
        emit(bits);
    }
}
