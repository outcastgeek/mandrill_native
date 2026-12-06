from effect.http.response import HttpBody, OwnedHttpBody, HttpResponseStorage
from effect.http.lifecycle import RegionalHttpBody
from effect.http.body import (
    HttpBodyMemory,
    HttpBodyMemoryCapacity,
    HttpBodyStorage,
    HttpBodyReadError,
)
from effect.http.headers import HttpHeaders
from effect.http.request import HttpStatus
from effect.encoding.bytes import ByteBuffer
from effect.memory.storage import (
    PreparedMemory,
    SharedSlot,
    Region,
    RegionKey,
    MemoryError,
)
from effect.runtime.poll import PendingOperation, RunContext
from effect.core.outcome import Outcome, FailureReason, Defect
from std.atomic import Atomic
from std.sys import size_of
from std.testing import assert_equal, assert_true


@fieldwise_init
struct Counters(Movable):
    var reads: Atomic[Int64]
    var aborts: Atomic[Int64]
    var closes: Atomic[Int64]
    var masks: Atomic[Int64]
    var starts: Atomic[Int64]


@fieldwise_init
struct Read(PendingOperation):
    comptime A = HttpBodyStorage
    comptime E = HttpBodyReadError
    var destination: Optional[HttpBodyStorage]
    var counters: SharedSlot[Counters]

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        if not context.interrupted():
            return None
        _ = self.counters._unsafe_mut_pointer()[].reads.fetch_add(1)
        return Outcome[Self.A, Self.E].success(self.destination.take())

    def cancelled(self) -> Self.E:
        return Self.E.from_defect(Defect(1, "read interrupted"))

    def driver_lost(self) -> Self.E:
        return Self.E.from_defect(Defect(2, "read lost"))


@fieldwise_init
struct Close(PendingOperation):
    comptime A = NoneType
    comptime E = Defect
    var counters: SharedSlot[Counters]

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        _ = self.counters._unsafe_mut_pointer()[].closes.fetch_add(1)
        self.counters._unsafe_mut_pointer()[].masks.store(
            Int64(context.mask_depth)
        )
        return Outcome[Self.A, Self.E].failure(Defect(12, "close failure"))

    def cancelled(self) -> Self.E:
        return Defect(1, "close interrupted")

    def driver_lost(self) -> Self.E:
        return Defect(2, "close lost")


@fieldwise_init
struct Body(HttpBody):
    comptime Read = Read
    comptime Close = Close
    var counters: SharedSlot[Counters]

    def read(
        self,
        var destination: HttpBodyStorage,
        memory: PreparedMemory,
        mut context: RunContext,
    ) raises MemoryError -> Self.Read:
        _ = self.counters._unsafe_mut_pointer()[].starts.fetch_add(1)
        return Self.Read(destination^, self.counters.try_clone())

    def abort(self) -> Outcome[NoneType, Defect]:
        _ = self.counters._unsafe_mut_pointer()[].aborts.fetch_add(1)
        return Outcome[NoneType, Defect].failure(Defect(11, "abort failure"))


struct Bodies:
    pass


def main() raises:
    var memory = PreparedMemory(16, 4096)
    var counter_slot = memory.reserve[Counters]()
    var counters = (
        counter_slot
        ^.initialize(
            Counters(
                Atomic(Int64(0)),
                Atomic(Int64(0)),
                Atomic(Int64(0)),
                Atomic(Int64(0)),
                Atomic(Int64(0)),
            )
        ).share()
    )
    var cells = Region[Bodies](RegionKey[Bodies](), 2, size_of[ByteBuffer]())
    var payloads = PreparedMemory(2, 64)
    var bodies = HttpBodyMemory.prepare(
        cells^, payloads, memory, HttpBodyMemoryCapacity(2, 16)
    )
    var prepared = HttpResponseStorage[Body, Int].reserve(memory, bodies, 1)
    var response = prepared^.bind(
        HttpStatus(200),
        HttpHeaders(),
        OwnedHttpBody(Body(counters.try_clone()), Close(counters.try_clone())),
    )
    var another = response.try_clone()
    var reading = response.read(memory)
    var full = False
    var before = memory.usage().active
    try:
        _ = another.read(memory)
    except error:
        full = error.code == MemoryError.NoSlot
    var untouched = (
        memory.usage().active == before
        and counters._unsafe_mut_pointer()[].starts.load() == 0
    )
    var context = RunContext()
    assert_true(not reading.poll(context))
    var closing = response^.close()
    assert_true(not closing.poll(context))
    assert_equal(counters._unsafe_mut_pointer()[].aborts.load(), 1)
    assert_equal(counters._unsafe_mut_pointer()[].closes.load(), 0)
    var closed_refused = False
    var closed_read = another.read(memory)
    var closed_ready = closed_read.poll(context)
    var closed_result = closed_ready.take()
    try:
        _ = closed_result^.take()
    except error:
        closed_refused = error.kind() == HttpBodyReadError.Provider
    _ = closed_read^
    var read = reading.poll(context)
    assert_true(Bool(read))
    _ = read^
    assert_true(not reading.poll(context))
    var done = closing.poll(context)
    var result = done.take()
    var failures = 0
    try:
        _ = result^.take()
    except reason:
        try:
            _ = reason^.into_primary()
        except compound:
            failures = compound.cleanups.count()
    assert_true(closed_refused)
    assert_true(full)
    assert_true(untouched)
    assert_equal(failures, 2)
    assert_equal(counters._unsafe_mut_pointer()[].reads.load(), 1)
    assert_equal(counters._unsafe_mut_pointer()[].closes.load(), 1)
    assert_equal(counters._unsafe_mut_pointer()[].masks.load(), 1)
    _ = reading^
    _ = closing^
    _ = another^
    # Dropping a pending close must not wait on a read still owned by this
    # same caller. Native close stays with the response until its final owner.
    var later = HttpResponseStorage[Body, Int].reserve(memory, bodies, 1)
    var response2 = later^.bind(
        HttpStatus(200),
        HttpHeaders(),
        OwnedHttpBody(Body(counters.try_clone()), Close(counters.try_clone())),
    )
    var alias = response2.try_clone()
    var read2 = response2.read(memory)
    var close2 = response2^.close()
    _ = close2.poll(context)
    _ = close2^
    var parked = counters._unsafe_mut_pointer()[].closes.load() == 1
    _ = read2^
    _ = alias^
    assert_true(parked)
    assert_equal(counters._unsafe_mut_pointer()[].aborts.load(), 2)
    assert_equal(counters._unsafe_mut_pointer()[].closes.load(), 2)
    # Caller masking shields a read from requester cancellation. Closing the
    # response still cancels the independently retained provider lifetime.
    var masked_storage = HttpResponseStorage[Body, Int].reserve(
        memory, bodies, 1
    )
    var masked_response = masked_storage^.bind(
        HttpStatus(200),
        HttpHeaders(),
        OwnedHttpBody(Body(counters.try_clone()), Close(counters.try_clone())),
    )
    var masked_read = masked_response.read(memory)
    var masked = RunContext()
    masked.mask_depth = 1
    masked.request_cancel()
    assert_true(not masked_read.poll(masked))
    assert_equal(counters._unsafe_mut_pointer()[].aborts.load(), 2)
    var masked_close = masked_response^.close()
    assert_true(not masked_close.poll(masked))
    var masked_ready = masked_read.poll(masked)
    assert_true(Bool(masked_ready))
    _ = masked_ready^
    var masked_done = masked_close.poll(masked)
    assert_true(Bool(masked_done))
    _ = masked_done^
    _ = masked_read^
    _ = masked_close^
    # Cancelling one requester signals the provider lifetime shared by its
    # siblings; each admitted read still reports its actual terminal result.
    var siblings_storage = HttpResponseStorage[Body, Int].reserve(
        memory, bodies, 2
    )
    var siblings = siblings_storage^.bind(
        HttpStatus(200),
        HttpHeaders(),
        OwnedHttpBody(Body(counters.try_clone()), Close(counters.try_clone())),
    )
    var first_read = siblings.read(memory)
    var second_read = siblings.read(memory)
    var first_context = RunContext()
    var second_context = RunContext()
    assert_true(not first_read.poll(first_context))
    assert_true(not second_read.poll(second_context))
    first_context.request_cancel()
    var first_ready = first_read.poll(first_context)
    var second_ready = second_read.poll(second_context)
    assert_true(Bool(first_ready))
    assert_true(Bool(second_ready))
    assert_true(first_ready.value().is_success())
    assert_true(second_ready.value().is_success())
    _ = first_ready^
    _ = second_ready^
    var siblings_close = siblings^.close()
    var siblings_done = siblings_close.poll(second_context)
    assert_true(Bool(siblings_done))
    _ = siblings_done^
    _ = first_read^
    _ = second_read^
    _ = siblings_close^
    var regional_body = (
        memory.reserve[Body]().initialize(Body(counters.try_clone())).share()
    )
    var regional_owned = OwnedHttpBody[Body].from_regional(
        regional_body^, Close(counters.try_clone())
    )
    var regional_storage = HttpResponseStorage[
        RegionalHttpBody[Body], Int
    ].reserve(memory, bodies, 1)
    var regional = regional_storage^.bind(
        HttpStatus(200), HttpHeaders(), regional_owned^
    )
    var regional_read = regional.read(memory)
    var regional_context = RunContext()
    assert_true(not regional_read.poll(regional_context))
    var regional_close = regional^.close()
    assert_true(not regional_close.poll(regional_context))
    var regional_ready = regional_read.poll(regional_context)
    assert_true(Bool(regional_ready))
    _ = regional_ready^
    var regional_closed = regional_close.poll(regional_context)
    assert_true(Bool(regional_closed))
    _ = regional_closed^
    _ = regional_read^
    _ = regional_close^
    _ = bodies^
    _ = counters^
    assert_equal(memory.usage().active, 0)
    assert_equal(payloads.usage().active, 0)
    print(
        "HTTP response preadmission, stop/read drain, abort then maskedclose"
        " and exact two cleanup defects: PASS"
    )
