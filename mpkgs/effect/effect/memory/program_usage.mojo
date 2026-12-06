"""Allocation-free snapshots of program-interface payload accounting.

Atomic fields are sampled separately using relaxed ordering. Concurrent callers
may advance counters between samples; this is not a transactional region usage
snapshot. Region usage also includes control records, alignment padding and
explicit clients that do not allocate through the program interface.
"""
from std.atomic import Atomic, Ordering


@fieldwise_init
struct ProgramAllocatorTraffic(ImplicitlyCopyable, Writable):
    var allocation_calls: Int
    var refused_calls: Int
    var live_payload: Int


@fieldwise_init
struct ProgramAllocatorUsage(ImplicitlyCopyable, Writable):
    var allocation_calls: Int
    var refused_calls: Int
    var deallocation_calls: Int
    var live_payload: Int
    var high_water_payload: Int
    var bootstrap_reserved: Int
    var process_reserved: Int
    var bootstrap: ProgramAllocatorTraffic
    var process: ProgramAllocatorTraffic


def _increment(mut counter: Atomic[Int]):
    while True:
        var expected = counter.load[ordering=Ordering.relaxed]()
        if expected == Int.max:
            return
        if counter.compare_exchange[
            success_ordering=Ordering.relaxed,
            failure_ordering=Ordering.relaxed,
        ](expected, expected + 1):
            return


def _raise_high_water(mut counter: Atomic[Int], live: Int):
    while True:
        var expected = counter.load[ordering=Ordering.relaxed]()
        if live <= expected:
            return
        if counter.compare_exchange[
            success_ordering=Ordering.relaxed,
            failure_ordering=Ordering.relaxed,
        ](expected, live):
            return


struct _TrafficCounters(Movable):
    var calls: Atomic[Int]
    var refusals: Atomic[Int]
    var live: Atomic[Int]

    def __init__(out self):
        self.calls = Atomic(0)
        self.refusals = Atomic(0)
        self.live = Atomic(0)

    def snapshot(self) -> ProgramAllocatorTraffic:
        return ProgramAllocatorTraffic(
            self.calls.load[ordering=Ordering.relaxed](),
            self.refusals.load[ordering=Ordering.relaxed](),
            self.live.load[ordering=Ordering.relaxed](),
        )


struct _ProgramCounters(Movable):
    var calls: Atomic[Int]
    var refusals: Atomic[Int]
    var frees: Atomic[Int]
    var live: Atomic[Int]
    var high_water: Atomic[Int]
    var bootstrap: _TrafficCounters
    var process: _TrafficCounters

    def __init__(out self):
        self.calls = Atomic(0)
        self.refusals = Atomic(0)
        self.frees = Atomic(0)
        self.live = Atomic(0)
        self.high_water = Atomic(0)
        self.bootstrap = _TrafficCounters()
        self.process = _TrafficCounters()

    def _unsafe_pointer(self) -> Pointer[Self, MutUntrackedOrigin]:
        # Only atomic fields are mutated through this invocation-local pointer.
        # Accounting operations never retain the pointer or its owner.
        return Pointer[Self, MutUntrackedOrigin](
            unsafe_from_address=Int(Pointer(to=self))
        )

    def allocation_attempt(self, bootstrap: Bool):
        var counters = self._unsafe_pointer()
        _increment(counters[].calls)
        if bootstrap:
            _increment(counters[].bootstrap.calls)
        else:
            _increment(counters[].process.calls)

    def allocation_refused(self, bootstrap: Bool):
        var counters = self._unsafe_pointer()
        _increment(counters[].refusals)
        if bootstrap:
            _increment(counters[].bootstrap.refusals)
        else:
            _increment(counters[].process.refusals)

    def allocation_succeeded(self, size: Int, bootstrap: Bool):
        # Matching live allocations fit within the disjoint selected backing.
        var counters = self._unsafe_pointer()
        var live = (
            counters[].live.fetch_add[ordering=Ordering.relaxed](size) + size
        )
        _raise_high_water(counters[].high_water, live)
        if bootstrap:
            _ = counters[].bootstrap.live.fetch_add[ordering=Ordering.relaxed](
                size
            )
        else:
            _ = counters[].process.live.fetch_add[ordering=Ordering.relaxed](
                size
            )

    def deallocated(self, size: Int, bootstrap: Bool):
        # The caller supplies the original provenance and requested payload size.
        var counters = self._unsafe_pointer()
        _increment(counters[].frees)
        _ = counters[].live.fetch_sub[ordering=Ordering.relaxed](size)
        if bootstrap:
            _ = counters[].bootstrap.live.fetch_sub[ordering=Ordering.relaxed](
                size
            )
        else:
            _ = counters[].process.live.fetch_sub[ordering=Ordering.relaxed](
                size
            )

    def snapshot(
        self, bootstrap_reserved: Int, process_reserved: Int
    ) -> ProgramAllocatorUsage:
        return ProgramAllocatorUsage(
            self.calls.load[ordering=Ordering.relaxed](),
            self.refusals.load[ordering=Ordering.relaxed](),
            self.frees.load[ordering=Ordering.relaxed](),
            self.live.load[ordering=Ordering.relaxed](),
            self.high_water.load[ordering=Ordering.relaxed](),
            bootstrap_reserved,
            process_reserved,
            self.bootstrap.snapshot(),
            self.process.snapshot(),
        )
