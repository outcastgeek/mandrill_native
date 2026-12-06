from effect import MemoryPlan


def main() raises:
    var local = UInt8(0)
    # expected-error: value passed to 'unsafe_static_backing' cannot be converted from 'Pointer[UInt8, origin_of(local)]' to 'Pointer[UInt8, ImmStaticOrigin]'
    var plan = MemoryPlan(
        unsafe_static_backing=Pointer(to=local), total_bytes=1
    )
    _ = plan
