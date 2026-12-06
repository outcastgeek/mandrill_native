from effect.time.schedule import Duration


def emit(bits: UInt64):
    try:
        var duration = Duration.from_seconds_f64(Float64(from_bits=bits))
        print(bits, duration.seconds(), duration.subsec_nanoseconds())
    except error:
        _ = error
        print(bits, "invalid")


def main():
    var cases = [
        UInt64(0),
        1,
        0x8000000000000000,
        0xBFF0000000000000,
        0x7FF0000000000000,
        0x7FF8000000000000,
        0x3F50000000000000,
        0x3F68000000000000,
        0x3FF0040000000000,
        0x3FF00C0000000000,
        0x43EFFFFFFFFFFFFF,
        0x43F0000000000000,
        0x3FEFFFFFFFBB34FD,
        0x3FEFFFFFFFBB7B5B,
    ]
    for bits in cases:
        emit(bits)
    var bits = UInt64(0x123456789ABCDEF0)
    for _ in range(2048):
        bits = bits * 6364136223846793005 + 1442695040888963407
        emit(bits)
