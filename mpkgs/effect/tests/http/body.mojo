from effect.http.body import (
    HttpBodyMemory,
    HttpBodyMemoryCapacity,
    TextFailure,
    HttpBodyText,
)
from effect.encoding.bytes import ByteBuffer
from effect.memory.storage import PreparedMemory, Region, RegionKey, MemoryError
from std.sys import size_of
from std.testing import assert_equal, assert_true


struct Bodies:
    pass


def legacy_body_owners() raises:
    var cells = Region[Bodies](RegionKey[Bodies](), 2, size_of[ByteBuffer]())
    var backing = PreparedMemory(2, 32)
    var controls = PreparedMemory(8, 512)
    var memory = HttpBodyMemory.prepare(
        cells^, backing, controls, HttpBodyMemoryCapacity(2, 8)
    )
    var first, authority = memory.reserve_read()
    var other, other_authority = memory.reserve_read()
    assert_true(authority.accepts(first))
    assert_true(not authority.accepts(other))
    var invalid: Array[UInt8, 2] = [UInt8(0xC3), UInt8(0x28)]
    first.append(Span(invalid))
    var decoded = first^.finish_text()
    var failed = False
    try:
        _ = decoded^.take()
    except error:
        failed = error.kind == TextFailure.Utf8 and len(error.body.value()) == 2
        assert_equal(error.body.value().as_span()[0], UInt8(0xC3))
    assert_true(failed)
    var data: Array[UInt8, 2] = [UInt8(0x6F), UInt8(0x6B)]
    other.append(Span(data))
    var text_result = other^.finish_text()
    var held: Optional[HttpBodyText]
    try:
        held = text_result^.take()
    except:
        raise Error("valid body text refused")
    var text = held.take()
    var retained = text.try_bytes()
    memory.close()
    _ = memory^
    assert_equal(text.as_str(), "ok")
    _ = text^
    assert_equal(retained.as_span()[0], UInt8(0x6F))
    _ = retained^
    _ = authority^
    _ = other_authority^
    assert_equal(backing.usage().active, 0)
    assert_equal(controls.usage().active, 0)
    print(
        "HTTP exact read quota, invalid UTF8 retains original bytes, immutable"
        " body outlives closed pool: PASS"
    )


from effect.memory.storage import MemoryPlan
from effect.http.memory import (
    HttpReadAdmission,
    HttpResponseMemory,
    HttpResponseMemoryCapacity,
)
from effect.http.headers import (
    HttpHeadersMemory,
    HttpHeadersCapacity,
    _HeaderCell,
)
from effect.core.defect import (
    PreparedPanicPool,
    PreparedPanicConfig,
    PanicMessageOverflow,
    PreparedUtf8DiagnosticPool,
)
from effect.runtime.poll import RunContext


struct Headers:
    pass


def plan_body_owners() raises:
    var plan = MemoryPlan(1024 * 1024)
    var capacity = HttpBodyMemoryCapacity(1, 8)
    var before = plan.assigned()
    var memory = HttpBodyMemory.prepare(plan, capacity)
    assert_equal(
        plan.assigned() - before, HttpBodyMemory.storage_bytes(capacity)
    )
    var body, authority = memory.reserve_read()
    body.append("body".as_bytes())
    var address = Int(body.as_span().unsafe_ptr())
    var bytes = body^.finish_bytes()
    assert_equal(Int(bytes.as_span().unsafe_ptr()), address)
    var alias = bytes.try_clone()
    _ = bytes^
    var full = False
    try:
        _ = memory.reserve_read()
    except error:
        full = error.code == MemoryError.NoSlot
    assert_true(full)
    _ = alias^
    var fresh, fresh_authority = memory.reserve_read()
    assert_true(not authority.accepts(fresh))
    assert_true(fresh_authority.accepts(fresh))
    assert_equal(len(fresh), 0)
    _ = fresh^
    var empty = HttpBodyMemory.prepare(plan, HttpBodyMemoryCapacity(1, 0))
    var zero, zero_authority = empty.reserve_read()
    assert_equal(zero.capacity(), 0)
    assert_true(zero_authority.accepts(zero))
    var empty_bytes = zero^.finish_bytes()
    assert_equal(len(empty_bytes), 0)


def read_driver_authorities() raises:
    var plan = MemoryPlan(1024 * 1024)
    var before = plan.assigned()
    var reads = HttpReadAdmission.prepare(plan, 1, 1)
    assert_equal(plan.assigned() - before, HttpReadAdmission.storage_bytes(1))
    reads.reset_idle()
    var drain = reads.admit_drain()
    var context = RunContext()
    assert_true(not drain.poll_ready(context))
    var permit = reads.admit()
    var capacity, driver = permit^.split()
    assert_equal(reads.active(), 1)
    var full = False
    try:
        _ = reads.admit()
    except error:
        full = error.code == MemoryError.NoSlot
    assert_true(full)
    capacity.retire()
    assert_equal(reads.active(), 0)
    reads.stop_now()
    assert_true(not reads.is_open())
    assert_true(not drain.poll_ready(context))
    driver.retire()
    assert_true(drain.poll_ready(context))
    var busy = False
    try:
        reads.reset_idle()
    except error:
        busy = error.code == MemoryError.Busy
    assert_true(busy)
    _ = drain^
    reads.reset_idle()
    assert_true(reads.is_open())
    var again = reads.admit()
    _ = again^


def response_memory_inventory() raises:
    var plan = MemoryPlan(4 * 1024 * 1024)
    var headers_slots = Region[Headers](
        RegionKey[Headers](), 1, size_of[_HeaderCell]()
    )
    var headers_backing = PreparedMemory(1, 512)
    var controls = PreparedMemory(8, 1024)
    var headers = HttpHeadersMemory.prepare(
        headers_slots^,
        headers_backing,
        controls,
        HttpHeadersCapacity(1, 1, 8, 8),
    )
    var panics = PreparedPanicPool.prepare(
        plan, PreparedPanicConfig(4, 64, PanicMessageOverflow.Summary)
    )
    var utf8 = PreparedUtf8DiagnosticPool.prepare(plan, 1)
    var bodies = HttpBodyMemory.prepare(plan, HttpBodyMemoryCapacity(1, 8))
    var capacity = HttpResponseMemoryCapacity(1, 1, 1, 1)
    var before = plan.assigned()
    var memory = HttpResponseMemory.prepare(
        plan, capacity, headers, panics, utf8, bodies
    )
    assert_equal(
        plan.assigned() - before, HttpResponseMemory.storage_bytes(capacity)
    )
    var alias = memory.try_clone()
    var reads = alias.reads.try_checkout()
    reads.value().reset_idle()
    var unavailable = False
    try:
        _ = memory.reads.try_checkout()
    except error:
        unavailable = error.code == MemoryError.NoSlot
    assert_true(unavailable)
    var lifetime = memory.lifetimes.reserve()
    _ = lifetime^
    _ = reads^
    var reused = memory.reads.try_checkout()
    reused.value().reset_idle()


def main() raises:
    legacy_body_owners()
    plan_body_owners()
    read_driver_authorities()
    response_memory_inventory()
