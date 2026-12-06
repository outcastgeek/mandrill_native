"""Explicitly factor a shared constructed service before two dependent branches."""
from effect.scope.layer import Layer
from effect.scope.owner import ScopeOwner
from effect.memory.storage import PreparedMemory, MemoryError, SharedSlot
from effect.core.outcome import Outcome, PrimaryOutcome
from std.atomic import Atomic
from std.testing import assert_equal

comptime Count = SharedSlot[Atomic[Int64]]


@fieldwise_init
struct Factory(Movable):
    var memory: PreparedMemory
    var acquisitions: Count
    var releases: Count


@fieldwise_init
struct Service(Movable):
    var state: Count
    var serial: Int


@fieldwise_init
struct Resource(Movable):
    var service: Service
    var releases: Count


def refuse(error: MemoryError) -> Int:
    return -error.code


def construct(
    factory: Factory, mut scope: ScopeOwner[Int], mut input: Int
) -> Outcome[Service, Int]:
    def acquire() raises Int {factory} -> Resource:
        try:
            var service_slot = factory.memory.reserve[Atomic[Int64]]()
            var state = service_slot^.initialize(Atomic[Int64](0)).share()
            var serial = (
                Int(factory.acquisitions._unsafe_mut_pointer()[].fetch_add(1))
                + 1
            )
            return Resource(
                Service(state^, serial), factory.releases.try_clone()
            )
        except error:
            raise refuse(error)

    def release(var resource: Resource) raises Int:
        _ = resource.releases._unsafe_mut_pointer()[].fetch_add(1)
        if resource.service.state.value().load() != 2:
            raise 77

    def project(resource: Resource) -> Outcome[Service, Int]:
        try:
            return Outcome[Service, Int].success(
                Service(
                    resource.service.state.try_clone(), resource.service.serial
                )
            )
        except error:
            return Outcome[Service, Int].failure(refuse(error))

    try:
        var view = scope.acquire(factory.memory, acquire, release, refuse)
        var projected = view.with_value(project)
        return projected.take()
    except error:
        return Outcome[Service, Int].failure(error)


def branch(
    capture: Int, mut scope: ScopeOwner[Int], mut service: Service
) -> Outcome[Int, Int]:
    var seen = Int(service.state._unsafe_mut_pointer()[].fetch_add(1)) + 1
    return Outcome[Int, Int].success(service.serial * 10 + seen)


def combine(var left: Int, var right: Int) -> Int:
    return left + right


def verify_layer_diamond() raises:
    var counters = PreparedMemory(2, 256)
    var acquire_slot = counters.reserve[Atomic[Int64]]()
    var acquisitions = acquire_slot^.initialize(Atomic[Int64](0)).share()
    var release_slot = counters.reserve[Atomic[Int64]]()
    var releases = release_slot^.initialize(Atomic[Int64](0)).share()
    var construction = PreparedMemory(5, 1024)
    var execution = PreparedMemory(5, 1024)
    var base = Layer[Int, Int, Service].make[Factory, construct, refuse](
        Factory(
            execution.try_clone(),
            acquisitions.try_clone(),
            releases.try_clone(),
        ),
        construction,
    )
    var left = Layer[Service, Int, Int].make[Int, branch, refuse](
        0, construction
    )
    var right = Layer[Service, Int, Int].make[Int, branch, refuse](
        0, construction
    )
    var branches = left^.merge[Int, Int, combine, refuse](right^, construction)
    var diamond = base^.provide[Int, refuse](branches^, construction)
    assert_equal(acquisitions.value().load(), 0)
    for expected in range(1, 3):
        var scope = ScopeOwner[Int]()
        var input = 0
        var outcome = diamond.build(scope, input)
        var result: Int
        try:
            result = outcome^.take()
        except:
            raise Error("diamond construction failed")
        assert_equal(result, expected * 20 + 3)
        assert_equal(acquisitions.value().load(), Int64(expected))
        assert_equal(releases.value().load(), Int64(expected - 1))
        assert_equal(execution.usage().active, 5)
        var report = scope.close_collect(PrimaryOutcome[Int].succeeded())
        assert_equal(report.count, 0)
        assert_equal(releases.value().load(), Int64(expected))
        assert_equal(execution.usage().active, 0)
    _ = diamond^
    assert_equal(construction.usage().active, 0)


def main() raises:
    verify_layer_diamond()
