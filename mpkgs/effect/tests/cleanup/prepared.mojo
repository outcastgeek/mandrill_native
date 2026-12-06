from std.testing import assert_equal, assert_true
from effect import (
    PreparedCleanupPool,
    PreparedCleanupConfig,
    PreparedCleanupReservation,
    PreparedCleanupAccumulator,
    PreparedExitMapper,
    CleanupReturnWaiter,
)
from effect.memory.storage import (
    MemoryPlan,
    PreparedMemory,
    MemoryError,
    ReturnListenerPool,
    Region,
    RegionKey,
    SharedSlot,
)
from effect.runtime.wake import _RunWake
from std.runtime._asyncrt import create_raising_task
from effect.core.outcome import (
    Outcome,
    FailureReason,
    Finalization,
    PrimaryOutcome,
    CleanupCustody,
    CleanupFailure,
    CleanupRecord,
    ReadyCleanup,
    Refusal,
    Defect,
    LibraryDefect,
    ProviderFailure,
)
from effect.core.cleanup import _overflow


def expected(value: Int) -> Int:
    return value


def defect_code(value: Defect) -> Int:
    return -value.code


def zero() -> Int:
    return 0


def refusal_code(value: Refusal) -> Int:
    return -value.code


def provider_code(value: ProviderFailure) -> Int:
    return -value.code


def reserve_work(
    config: PreparedCleanupConfig[Int], controls: PreparedMemory, mut calls: Int
) raises MemoryError -> PreparedCleanupReservation[Int]:
    var result = config.reserve_failures(controls)
    calls += 1
    return result^


def source(memory: PreparedMemory) raises MemoryError -> FailureReason[Int]:
    var first = memory.reserve[CleanupRecord[Int]]()
    var second = memory.reserve[CleanupRecord[Int]]()
    var third = memory.reserve[CleanupRecord[Int]]()
    var report = Finalization(
        PrimaryOutcome[Int].failed(13),
        ReadyCleanup(first^, CleanupFailure[Int].failure(17)),
    )
    report.append_cleanup(
        ReadyCleanup(second^, CleanupFailure[Int].failure(19))
    )
    report.append_cleanup(ReadyCleanup(third^, CleanupFailure[Int].failure(23)))
    return FailureReason[Int].finalization_failed(report^)


struct FrameListeners:
    pass


__async def wait_result(
    mut waiter: CleanupReturnWaiter[Int], mut wake: _RunWake
) raises -> Outcome[NoneType, MemoryError]:
    var result = __await waiter.wait_pair_available(wake)
    return result^


def report_of(
    var outcome: Outcome[Int, FailureReason[Int]]
) raises -> Finalization[Int]:
    try:
        _ = outcome^.take()
    except reason:
        try:
            _ = reason^.into_primary()
        except details:
            return details^
    raise Error("expected finalization")


def accumulator_rejoin() raises:
    var plan = MemoryPlan(131072)
    var pool = PreparedCleanupPool[Int].prepare(plan, 1, 1)
    var frames = PreparedMemory(1, 64)
    var config = PreparedCleanupConfig.new(pool.try_clone(), frames.try_clone())
    var controls = PreparedMemory(8, 512)
    var accumulation = config.reserve_failures(controls).into_accumulator(
        Outcome[Int, FailureReason[Int]].success(42)
    )
    var outcome, spare = accumulation^.into_parts()
    assert_true(Bool(spare))
    assert_equal(pool.usage().active, 1)
    try:
        accumulation = PreparedCleanupAccumulator[Int, Int].rejoin(
            outcome^, spare^
        )
    except refused:
        raise Error("prepared success could not rejoin")
    var success = 0
    try:
        success = accumulation^.finish().take()
    except reason:
        pass
    assert_equal(success, 42)
    assert_equal(pool.usage().active, 0)
    accumulation = config.reserve_failures(controls).into_accumulator(
        Outcome[Int, FailureReason[Int]].failure(FailureReason[Int].expected(7))
    )
    outcome, spare = accumulation^.into_parts()
    assert_true(Bool(spare))
    try:
        accumulation = PreparedCleanupAccumulator[Int, Int].rejoin(
            outcome^, spare^
        )
    except refused:
        raise Error("prepared primary could not rejoin")
    assert_equal(
        Bool(accumulation.append_reason(FailureReason[Int].expected(13))), False
    )
    assert_equal(
        Bool(accumulation.append_reason(FailureReason[Int].expected(17))), False
    )
    assert_equal(
        Bool(accumulation.append_reason(FailureReason[Int].expected(19))), False
    )
    outcome, spare = accumulation^.into_parts()
    assert_equal(Bool(spare), False)
    assert_equal(pool.usage().active, 1)
    assert_equal(frames.usage().active, 1)
    var attempts = controls.usage().attempts
    try:
        accumulation = PreparedCleanupAccumulator[Int, Int].rejoin(
            outcome^, spare^
        )
    except refused:
        raise Error("prepared finalization could not rejoin")
    assert_equal(
        Bool(accumulation.append_reason(FailureReason[Int].expected(23))), False
    )
    assert_equal(controls.usage().attempts, attempts)
    var report = report_of(accumulation^.finish())
    assert_equal(
        report.primary.visit(
            zero, expected, defect_code, zero, refusal_code, provider_code
        ),
        7,
    )
    assert_equal(report.cleanups.count(), 3)
    var first = report.cleanups.pop()
    assert_equal(
        first.take().visit(
            expected, defect_code, zero, refusal_code, provider_code
        ),
        13,
    )
    var second = report.cleanups.pop()
    assert_equal(
        second.take().visit(
            expected, defect_code, zero, refusal_code, provider_code
        ),
        17,
    )
    var summary = report.cleanups.pop_ready()
    var overflow = (
        summary.value()
        ._unsafe_owner.value()
        ._unsafe_failure.value()
        .visit(
            lambda (value: Int) -> Optional[LibraryDefect]: None,
            _overflow,
            lambda () -> Optional[LibraryDefect]: None,
            lambda (value: Refusal) -> Optional[LibraryDefect]: None,
            lambda (value: ProviderFailure) -> Optional[LibraryDefect]: None,
        )
    )
    assert_equal(overflow.value().omitted, UInt(2))
    _ = report^
    assert_equal(pool.usage().active, 1)
    _ = summary^
    assert_equal(pool.usage().active, 0)
    assert_equal(frames.usage().active, 0)
    var ordinary = PreparedMemory(3, 512)
    var rejected = False
    var ordinary_outcome = Outcome[Int, FailureReason[Int]].failure(
        source(ordinary)
    )
    try:
        _ = PreparedCleanupAccumulator[Int, Int].rejoin(ordinary_outcome^)
    except preserved:
        var original, unused = preserved^
        assert_equal(Bool(unused), False)
        var original_report = report_of(original^)
        assert_equal(original_report.cleanups.count(), 3)
        assert_equal(
            original_report.primary.visit(
                zero, expected, defect_code, zero, refusal_code, provider_code
            ),
            13,
        )
        rejected = True
    assert_true(rejected)
    assert_equal(ordinary.usage().active, 0)


@fieldwise_init
struct DroppedItem(Movable):
    var drops: SharedSlot[Int]

    def __deinit__(deinit self):
        self.drops._unsafe_mut_pointer()[] += 1
        _ = self.drops^


def constructor_keeps_existing_suffix() raises:
    var counts = PreparedMemory(1, 128)
    var drops = counts.reserve[Int]().initialize(0).share()
    var source_memory = PreparedMemory(3, 512)
    var source_report = Finalization(
        PrimaryOutcome[DroppedItem].succeeded(),
        ReadyCleanup(
            source_memory.reserve[CleanupRecord[DroppedItem]](),
            CleanupFailure[DroppedItem].failure(DroppedItem(drops.try_clone())),
        ),
    )
    source_report.append_cleanup(
        ReadyCleanup(
            source_memory.reserve[CleanupRecord[DroppedItem]](),
            CleanupFailure[DroppedItem].failure(DroppedItem(drops.try_clone())),
        )
    )
    source_report.append_cleanup(
        ReadyCleanup(
            source_memory.reserve[CleanupRecord[DroppedItem]](),
            CleanupFailure[DroppedItem].failure(DroppedItem(drops.try_clone())),
        )
    )
    var plan = MemoryPlan(131072)
    var pool = PreparedCleanupPool[DroppedItem].prepare(plan, 1, 0)
    var config = PreparedCleanupConfig.new(
        pool.try_clone(), PreparedMemory(1, 64)
    )
    var controls = PreparedMemory(8, 512)
    var accumulation = config.reserve_failures(controls).into_accumulator(
        Outcome[Int, FailureReason[DroppedItem]].failure(
            FailureReason[DroppedItem].finalization_failed(source_report^)
        )
    )
    assert_equal(drops.value(), 0)
    assert_equal(
        Bool(
            accumulation.append_reason(
                FailureReason[DroppedItem].expected(
                    DroppedItem(drops.try_clone())
                )
            )
        ),
        False,
    )
    assert_equal(drops.value(), 3)
    var done = accumulation^.finish()
    _ = done^
    assert_equal(drops.value(), 4)
    assert_equal(pool.usage().active, 0)
    assert_equal(source_memory.usage().active, 0)


@fieldwise_init
struct MappedItem(Movable):
    var value: Int
    var calls: SharedSlot[Int]

    def __deinit__(deinit self):
        # Omitted suffix destructors observe primary and first already mapped.
        if self.value > 17 and self.calls.value() != 1317:
            self.calls._unsafe_mut_pointer()[] = -1000


def prepared_mapping() raises:
    var plan = MemoryPlan(131072)
    var pool = PreparedCleanupPool[Int].prepare(plan, 1, 0)
    var config = PreparedCleanupConfig.new(
        pool.try_clone(), PreparedMemory(1, 64)
    )
    var controls = PreparedMemory(8, 512)
    var diagnostics = PreparedMemory(3, 1024)
    var calls = 0

    def mapper(var value: Int) {mut calls} -> Int:
        calls = calls * 100 + value
        return value + 1

    var admitted = PreparedExitMapper[Int].admit(config, controls)
    var eager = admitted^.map(
        Outcome[Int, FailureReason[Int]].failure(source(diagnostics)), mapper
    )
    assert_equal(calls, 13171923)
    _ = eager^
    assert_equal(pool.usage().active, 0)
    admitted = PreparedExitMapper[Int].admit(config, controls)
    calls = 0
    var retained = admitted^.map_retained(
        Outcome[Int, FailureReason[Int]].failure(source(diagnostics)), mapper
    )
    assert_equal(calls, 1317)
    _ = retained^
    admitted = PreparedExitMapper[Int].admit(config, controls)
    calls = 0
    var selected = admitted^.map_retained(
        Outcome[Int, FailureReason[Int]].failure(source(diagnostics)), 2, mapper
    )
    assert_equal(calls, 13171923)
    _ = selected^
    var wider_pool = PreparedCleanupPool[Int].prepare(plan, 1, 2)
    var wider = PreparedCleanupConfig.new(
        wider_pool.try_clone(), PreparedMemory(1, 64)
    )
    var wider_target = PreparedExitMapper[Int].admit(wider, controls)
    calls = 0
    var narrow = wider_target^.map_retained(
        Outcome[Int, FailureReason[Int]].failure(source(diagnostics)), 0, mapper
    )
    assert_equal(calls, 1317)
    _ = narrow^
    assert_equal(wider_pool.usage().active, 0)
    var counts = PreparedMemory(1, 512)
    var observed = counts.reserve[Int]().initialize(0).share()
    var report = Finalization(
        PrimaryOutcome[MappedItem].failed(MappedItem(13, observed.try_clone())),
        ReadyCleanup(
            diagnostics.reserve[CleanupRecord[MappedItem]](),
            CleanupFailure[MappedItem].failure(
                MappedItem(17, observed.try_clone())
            ),
        ),
    )
    report.append_cleanup(
        ReadyCleanup(
            diagnostics.reserve[CleanupRecord[MappedItem]](),
            CleanupFailure[MappedItem].failure(
                MappedItem(19, observed.try_clone())
            ),
        )
    )
    report.append_cleanup(
        ReadyCleanup(
            diagnostics.reserve[CleanupRecord[MappedItem]](),
            CleanupFailure[MappedItem].failure(
                MappedItem(23, observed.try_clone())
            ),
        )
    )

    def ordered_mapper(var value: MappedItem) -> Int:
        value.calls._unsafe_mut_pointer()[] = (
            value.calls.value() * 100 + value.value
        )
        return value.value

    admitted = PreparedExitMapper[Int].admit(config, controls)
    var ordered = admitted^.map_retained(
        Outcome[Int, FailureReason[MappedItem]].failure(
            FailureReason[MappedItem].finalization_failed(report^)
        ),
        ordered_mapper,
    )
    assert_equal(observed.value(), 1317)
    _ = ordered^
    _ = observed^
    assert_equal(counts.usage().active, 0)
    assert_equal(pool.usage().active, 0)
    assert_equal(diagnostics.usage().active, 0)


def unavailable_pairs(buffer_count: Int, frame_count: Int) raises:
    var plan = MemoryPlan(131072)
    var pool = PreparedCleanupPool[Int].prepare_with_return_listeners(
        plan, buffer_count, 0, 1
    )
    var frames = PreparedMemory(frame_count, 64)
    var region = Region[FrameListeners](
        RegionKey[FrameListeners](), 1, ReturnListenerPool.layout().size()
    )
    frames.prepare_return_listeners(ReturnListenerPool.prepare(region^))
    var config = PreparedCleanupConfig.new(pool.try_clone(), frames.try_clone())
    var waiter = config.subscribe_returns()
    var controls = PreparedMemory(1, 1024)
    var wake = _RunWake.prepare(controls)
    var task = create_raising_task(wait_result(waiter, wake))
    var result = task^.wait()
    var failed = False
    try:
        _ = result^.take()
    except error:
        failed = error.code == MemoryError.NoSlot
    assert_true(failed)
    var refused = False
    try:
        _ = waiter.try_reserve_pair()
    except error:
        refused = error.code == MemoryError.NoSlot
    assert_true(refused)
    assert_equal(pool.usage().active, 0)
    assert_equal(frames.usage().active, 0)


def return_pairs() raises:
    var plan = MemoryPlan(131072)
    var before = plan.assigned()
    var pool = PreparedCleanupPool[Int].prepare_with_return_listeners(
        plan, 2, 0, 1
    )
    assert_equal(
        plan.assigned() - before,
        PreparedCleanupPool[Int].storage_bytes_with_return_listeners(2, 0, 1),
    )
    var frames = PreparedMemory(2, 64)
    var config = PreparedCleanupConfig.new(pool.try_clone(), frames.try_clone())
    # A frame-listener refusal must return the already admitted buffer listener.
    var refused = False
    try:
        _ = config.subscribe_returns()
    except error:
        refused = error.code == MemoryError.NoSlot
    assert_true(refused)
    _ = config^
    var region = Region[FrameListeners](
        RegionKey[FrameListeners](), 1, ReturnListenerPool.layout().size()
    )
    frames.prepare_return_listeners(ReturnListenerPool.prepare(region^))
    config = PreparedCleanupConfig.new(pool.try_clone(), frames.try_clone())
    var waiter = config.subscribe_returns()
    refused = False
    try:
        _ = config.subscribe_returns()
    except error:
        refused = error.code == MemoryError.NoSlot
    assert_true(refused)
    var controls = PreparedMemory(8, 512)
    var wake = _RunWake.prepare(controls)
    var immediate = create_raising_task(wait_result(waiter, wake))
    var ready = immediate^.wait()
    var available = False
    try:
        _ = ready^.take()
        available = True
    except error:
        pass
    assert_true(available)
    var first, second = waiter.try_reserve_pair()
    assert_equal(pool.usage().active, 2)
    assert_equal(frames.usage().active, 2)
    _ = second^
    # A failed second pair reservation must return its first pair completely.
    refused = False
    try:
        _ = waiter.try_reserve_pair()
    except error:
        refused = error.code == MemoryError.NoSlot
    assert_true(refused)
    assert_equal(pool.usage().active, 1)
    assert_equal(frames.usage().active, 1)
    var preserved = False
    try:
        var held = config.reserve_failures(controls)
        try:
            _ = config.reserve(
                Outcome[Int, FailureReason[Int]].success(42), controls
            )
        except pair:
            var error, primary = pair^
            assert_equal(error.code, MemoryError.NoSlot)
            var value = 0
            try:
                value = primary^.take()
            except reason:
                pass
            assert_equal(value, 42)
            preserved = True
        var direct_preserved = False
        try:
            _ = pool.reserve_accumulator(
                frames, Outcome[Int, FailureReason[Int]].success(43), controls
            )
        except pair:
            var error, primary = pair^
            assert_equal(error.code, MemoryError.NoSlot)
            var value = 0
            try:
                value = primary^.take()
            except reason:
                pass
            assert_equal(value, 43)
            direct_preserved = True
        assert_true(direct_preserved)
        _ = held^
    except error:
        pass
    assert_true(preserved)
    # Await availability while an actual pair is retained, then return it.
    var waiting = create_raising_task(wait_result(waiter, wake))
    _ = first^
    var resumed = waiting^.wait()
    available = False
    try:
        _ = resumed^.take()
        available = True
    except error:
        pass
    assert_true(available)
    assert_equal(pool.usage().active, 0)
    assert_equal(frames.usage().active, 0)
    _ = waiter^
    var reused = config.subscribe_returns()
    frames.close()
    var closed = create_raising_task(wait_result(reused, wake))
    var closed_result = closed^.wait()
    var failed = False
    try:
        _ = closed_result^.take()
    except error:
        failed = error.code == MemoryError.Closed
    assert_true(failed)
    _ = reused^
    _ = wake^
    assert_equal(controls.usage().active, 0)


def main() raises:
    constructor_keeps_existing_suffix()
    accumulator_rejoin()
    prepared_mapping()
    return_pairs()
    unavailable_pairs(1, 2)
    unavailable_pairs(2, 1)
    var plan = MemoryPlan(131072)
    var before = plan.assigned()
    var pool = PreparedCleanupPool[Int].prepare(plan, 2, 1)
    assert_equal(
        plan.assigned() - before, PreparedCleanupPool[Int].storage_bytes(2, 1)
    )
    var frames = PreparedMemory(1, 64)
    var controls = PreparedMemory(8, 512)
    var config = PreparedCleanupConfig.new(pool.try_clone(), frames.try_clone())
    var calls = 0
    var admitted = reserve_work(config, controls, calls)
    assert_equal(calls, 1)
    assert_equal(pool.usage().active, 1)
    assert_equal(frames.usage().active, 1)
    var refused = False
    try:
        _ = reserve_work(config, controls, calls)
    except error:
        assert_equal(error.code, MemoryError.NoSlot)
        refused = True
    assert_true(refused)
    assert_equal(calls, 1)
    assert_equal(pool.usage().active, 1)
    var diagnostics = PreparedMemory(3, 512)
    var result = CleanupCustody[Int]()
    var attempt = controls.usage().attempts
    admitted^.append(result, source(diagnostics))
    assert_equal(controls.usage().attempts, attempt)
    assert_equal(diagnostics.usage().active, 0)
    assert_equal(result.count(), 3)
    assert_equal(controls.usage().active, 0)
    assert_equal(pool.usage().active, 1)
    assert_equal(frames.usage().active, 1)
    var first = result.pop()
    assert_equal(
        first.take().visit(
            expected, defect_code, zero, refusal_code, provider_code
        ),
        13,
    )
    assert_equal(pool.usage().active, 1)
    var second = result.pop()
    assert_equal(
        second.take().visit(
            expected, defect_code, zero, refusal_code, provider_code
        ),
        17,
    )
    assert_equal(frames.usage().active, 1)
    var summary = result.pop()
    var overflow = summary.value().visit(
        lambda (value: Int) -> Optional[LibraryDefect]: None,
        _overflow,
        lambda () -> Optional[LibraryDefect]: None,
        lambda (value: Refusal) -> Optional[LibraryDefect]: None,
        lambda (value: ProviderFailure) -> Optional[LibraryDefect]: None,
    )
    assert_true(Bool(overflow))
    assert_equal(overflow.value().omitted, UInt(2))
    assert_equal(overflow.value().saturated, False)
    _ = summary^
    assert_equal(pool.usage().active, 0)
    assert_equal(frames.usage().active, 0)
    var retry = reserve_work(config, controls, calls)
    assert_equal(calls, 2)
    _ = retry^
    assert_equal(pool.usage().active, 0)
    assert_equal(frames.usage().active, 0)

    var incoming = config.reserve_failures(controls)
    var accumulation = incoming^.into_accumulator(
        Outcome[Int, FailureReason[Int]].failure(FailureReason[Int].expected(7))
    )
    var before_append = controls.usage().attempts
    assert_equal(
        Bool(accumulation.append_reason(FailureReason[Int].expected(13))), False
    )
    assert_equal(
        Bool(accumulation.append_reason(FailureReason[Int].expected(17))), False
    )
    assert_equal(
        Bool(accumulation.append_reason(FailureReason[Int].expected(19))), False
    )
    assert_equal(
        Bool(accumulation.append_reason(FailureReason[Int].expected(23))), False
    )
    assert_equal(
        Bool(
            accumulation.append_reason(
                FailureReason[Int].defected(
                    Defect.library(
                        LibraryDefect.cleanup_overflow(UInt.max - 1, False)
                    )
                )
            )
        ),
        False,
    )
    assert_equal(controls.usage().attempts, before_append)
    assert_equal(pool.usage().active, 1)
    var completed = accumulation^.finish()
    var final_report: Optional[Finalization[Int]] = None
    try:
        _ = completed^.take()
    except reason:
        try:
            _ = reason^.into_primary()
        except details:
            final_report = details^
    assert_true(Bool(final_report))
    assert_equal(
        final_report.value().primary.visit(
            zero, expected, defect_code, zero, refusal_code, provider_code
        ),
        7,
    )
    assert_equal(final_report.value().cleanups.count(), 3)
    var entry = final_report.value().cleanups.pop()
    assert_equal(
        entry.take().visit(
            expected, defect_code, zero, refusal_code, provider_code
        ),
        13,
    )
    entry = final_report.value().cleanups.pop()
    assert_equal(
        entry.take().visit(
            expected, defect_code, zero, refusal_code, provider_code
        ),
        17,
    )
    entry = final_report.value().cleanups.pop()
    var merged = entry.value().visit(
        lambda (value: Int) -> Optional[LibraryDefect]: None,
        _overflow,
        lambda () -> Optional[LibraryDefect]: None,
        lambda (value: Refusal) -> Optional[LibraryDefect]: None,
        lambda (value: ProviderFailure) -> Optional[LibraryDefect]: None,
    )
    assert_equal(merged.value().omitted, UInt.max)
    assert_true(merged.value().saturated)
    _ = entry^
    _ = final_report^
    assert_equal(pool.usage().active, 0)
    assert_equal(frames.usage().active, 0)

    var ordinary = PreparedCleanupReservation[Int](
        controls.reserve[CleanupRecord[Int]]()
    )
    var spare = controls.reserve[CleanupRecord[Int]]()
    var unbounded = ordinary^.into_accumulator(
        Outcome[Int, FailureReason[Int]].failure(FailureReason[Int].expected(7))
    )
    assert_equal(unbounded.is_prepared(), False)
    before_append = controls.usage().attempts
    assert_equal(
        Bool(unbounded.append_reason(FailureReason[Int].expected(13))), False
    )
    var preserved = unbounded.append_reason(FailureReason[Int].expected(17))
    assert_true(Bool(preserved))
    assert_equal(Bool(unbounded.append_reason(preserved.take(), spare^)), False)
    assert_equal(controls.usage().attempts, before_append)
    var ordinary_done = unbounded^.finish()
    _ = ordinary_done^
    assert_equal(controls.usage().active, 0)

    # Outcome count is independent of unused frame and caller control space.
    var one = PreparedCleanupPool[Int].prepare(plan, 1, 0)
    var enough_frames = PreparedMemory(4, 64)
    var selected = PreparedCleanupConfig.new(
        one.try_clone(), enough_frames.try_clone()
    )
    var held = selected.reserve_failures(controls)
    refused = False
    try:
        _ = selected.reserve_failures(controls)
    except error:
        refused = error.code == MemoryError.NoSlot
    assert_true(refused)
    assert_equal(one.usage().active, 1)
    assert_equal(enough_frames.usage().active, 1)
    _ = held^
    assert_equal(one.usage().active, 0)
    assert_equal(enough_frames.usage().active, 0)
    print(
        "Prepared cleanup: independent frame/outcome refusal before work,"
        " nested primary flattening, N+2 quota, exact overflow, last-owner"
        " retention and reuse passed"
    )
