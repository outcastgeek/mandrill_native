from effect.http.request import (
    HttpRequestMemory,
    HttpRequestMemoryCapacity,
    HttpMethod,
    HttpRequestText,
    HttpRequestBytes,
    HttpStatus,
)
from effect.http.headers import HttpHeaders
from effect.encoding.bytes import ByteBuffer
from effect.memory.storage import PreparedMemory, Region, RegionKey, MemoryError
from std.sys import size_of
from std.testing import assert_equal, assert_true, assert_false


struct URLs:
    pass


struct Methods:
    pass


struct Bodies:
    pass


def refusal[
    T: Movable & Deinitable, F: def() raises MemoryError -> T
](factory: F, code: Int) raises:
    var refused = False
    try:
        _ = factory()
    except error:
        assert_equal(error.code, code)
        refused = True
    assert_true(refused)


def payload_quotas() raises:
    var urls = Region[URLs](RegionKey[URLs](), 1, size_of[ByteBuffer]())
    var methods = Region[Methods](
        RegionKey[Methods](), 1, size_of[ByteBuffer]()
    )
    var bodies = Region[Bodies](RegionKey[Bodies](), 1, size_of[ByteBuffer]())
    var memory = HttpRequestMemory.prepare(
        urls^,
        methods^,
        bodies^,
        PreparedMemory(3, 128),
        PreparedMemory(16, 512),
        HttpRequestMemoryCapacity(1, 8, 1, 4, 1, 3),
    )
    assert_true(
        HttpRequestMemory.storage_bytes(
            HttpRequestMemoryCapacity(1, 8, 1, 4, 1, 3)
        )
        > 15
    )
    var method = memory.extension_method("é")
    var data: Array[UInt8, 3] = [0, 255, 1]
    var body = memory.body(Span(data))
    var url = memory.url("é/route")
    var too_big: Array[UInt8, 4] = [0, 1, 2, 3]

    def oversized_url() raises MemoryError {memory} -> HttpRequestText:
        return memory.url("123456789")

    def oversized_method() raises MemoryError {memory} -> HttpMethod:
        return memory.extension_method("12345")

    def oversized_body() raises MemoryError {
        memory, too_big
    } -> HttpRequestBytes:
        return memory.body(Span(too_big))

    # A saturated physical pool refuses its checkout before measuring width.
    refusal[HttpRequestText](oversized_url, MemoryError.NoSlot)
    refusal[HttpMethod](oversized_method, MemoryError.NoSlot)
    refusal[HttpRequestBytes](oversized_body, MemoryError.NoSlot)
    assert_equal(url.as_str(), "é/route")
    var alias = url.try_clone()
    assert_true(alias == url)
    _ = url^
    _ = alias^
    var parts: Array[StaticString, 2] = ["é", "/route"]
    var assembled = memory.url_parts(Span(parts))
    assert_equal(assembled.as_str(), "é/route")
    _ = assembled^
    var empty_parts = Array[StaticString, 0](fill="")
    var empty = memory.url_parts(Span(empty_parts))
    assert_equal(len(empty), 0)
    _ = empty^
    _ = method^
    _ = body^
    refusal[HttpRequestText](oversized_url, MemoryError.ValueTooLarge)
    refusal[HttpMethod](oversized_method, MemoryError.ValueTooLarge)
    refusal[HttpRequestBytes](oversized_body, MemoryError.ValueTooLarge)
    var unusual = memory.extension_method("")
    guard case .some(extension) = unusual.extension_name() else:
        raise Error("expected extension method")
    assert_equal(extension, "")
    var copied = unusual.try_clone()
    assert_true(unusual == copied)
    assert_false(unusual == HttpMethod.get())
    assert_true(HttpStatus(200).is_success())
    assert_true(HttpStatus(299).is_success())
    assert_false(HttpStatus(199).is_success())
    assert_false(HttpStatus(300).is_success())
    # The public UInt16 status constructor has no extra HTTP-range gate.
    assert_false(HttpStatus(0).is_success())
    assert_false(HttpStatus(UInt16.max).is_success())


def main() raises:
    payload_quotas()
    var urls = Region[URLs](RegionKey[URLs](), 1, size_of[ByteBuffer]())
    var methods = Region[Methods](
        RegionKey[Methods](), 1, size_of[ByteBuffer]()
    )
    var bodies = Region[Bodies](RegionKey[Bodies](), 1, size_of[ByteBuffer]())
    var backing = PreparedMemory(3, 128)
    var controls = PreparedMemory(10, 512)
    var memory = HttpRequestMemory.prepare(
        urls^,
        methods^,
        bodies^,
        backing,
        controls,
        HttpRequestMemoryCapacity(1, 32, 1, 8, 1, 4),
    )
    var bad: Array[UInt8, 5] = [1, 2, 3, 4, 5]
    var refused = False
    try:
        _ = memory.request_with_body(
            "/a", HttpMethod.get(), HttpHeaders(), Span(bad)
        )
    except error:
        refused = error.code == MemoryError.ValueTooLarge
    assert_true(refused)
    var data: Array[UInt8, 2] = [UInt8(41), UInt8(42)]
    var request = memory.request_with_body(
        "/a", HttpMethod.post(), HttpHeaders(), Span(data)
    )
    assert_equal(request.url.as_str(), "/a")
    var copied = request.try_clone()
    _ = request^
    var saturated = False
    try:
        _ = memory.url("/b")
    except error:
        saturated = error.code == MemoryError.NoSlot
    assert_true(saturated)
    _ = memory^
    assert_equal(copied.url.as_str(), "/a")
    assert_equal(copied.options.body.value().as_span()[1], UInt8(42))
    _ = copied^
    assert_equal(backing.usage().active, 0)
    assert_equal(controls.usage().active, 0)
    print(
        "HTTP request fields preflight atomically, retain physical quota across"
        " clone, and outlive memory descriptor: PASS"
    )
