"""Prepared metric identity, aggregation and retained snapshot contracts."""
from effect import (
    MemoryPlan,
    Partition,
    RegionKey,
    MemoryError,
    PreparedMemory,
    Effect,
    prepared,
)
from effect.encoding.bytes import PreparedBytePool, ByteBuffer
from effect.memory.storage import Region
from std.sys import size_of
from effect.services.metric import (
    GaugeValue,
    MetricAggregate,
    MetricValue,
    MetricKind,
    MetricDomain,
    MetricError,
    PreparedMetricError,
    PreparedMetricRecorder,
    PreparedMetricCapacity,
    MetricName,
    MetricDescriptor,
    MetricLabels,
    MetricSample,
    MemoryMetricRecorder,
    MetricCapacity,
    MetricFormatError,
    HasMetricRecorder,
    record_metric,
    PreparedMetricDraft,
)
from effect.time.schedule import Duration
from std.testing import assert_equal
from std.math import inf, nan
from effect.services.text import PreparedText
from effect.core.computation import HasMemory
from effect.core.outcome import (
    FailurePolicy,
    Refusal,
    ProviderFailure,
    Defect,
    Finalization,
)


struct IdSlots:
    pass


struct IdBytes:
    pass


struct DraftSlots:
    pass


struct DraftBytes:
    pass


struct Controls:
    pass


struct States:
    pass


struct Snapshots:
    pass


def sample(
    var name: String, value: MetricValue, controls: PreparedMemory
) raises -> MetricSample:
    return MetricSample(
        MetricDescriptor(MetricName(name^, controls), value.kind, .general),
        MetricLabels(),
        value,
    )


def overflow_format(mut text: PreparedText) raises MetricFormatError:
    text.write_string(
        "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx"
    )
    raise MetricFormatError(1)


def refuse_format(mut text: PreparedText) raises MetricFormatError:
    text.write_string("partial")
    raise MetricFormatError(1)


@fieldwise_init
struct Environment(HasMemory, HasMetricRecorder):
    comptime Recorder = MemoryMetricRecorder
    var storage: PreparedMemory
    var selected: MemoryMetricRecorder

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.storage

    def metric_recorder(ref self) -> ref[self] MemoryMetricRecorder:
        return self.selected


struct Errors(FailurePolicy):
    comptime E = PreparedMetricError

    def __init__(out self):
        pass

    def refusal(self, var reason: Refusal) -> PreparedMetricError:
        return PreparedMetricError(MetricError(MetricError.CapacityReached))

    def interruption(self) -> PreparedMetricError:
        return PreparedMetricError(MetricError(101))

    def provider_failure(self, reason: ProviderFailure) -> PreparedMetricError:
        return PreparedMetricError(MetricError(102))

    def defect(self, var reason: Defect) -> PreparedMetricError:
        return PreparedMetricError(MetricError(103))

    def finalization(
        self, var reason: Finalization[PreparedMetricError]
    ) -> PreparedMetricError:
        return PreparedMetricError(MetricError(104))


def on_memory(reason: MemoryError) -> PreparedMetricError:
    return PreparedMetricError(reason)


def metric_factory(
    var input: MetricSample, mut env: Environment
) -> Effect[NoneType, PreparedMetricError, Environment]:
    return record_metric[Environment, on_memory](input^, env.memory())


def foreign_draft(draft: PreparedMetricDraft[2]) raises:
    var states = PreparedMemory(1, 4096)
    var backing = PreparedMemory(2, 128)
    var controls = PreparedMemory(6, 1024)
    var identities = PreparedBytePool(
        Region[IdSlots](RegionKey[IdSlots](), 1, size_of[ByteBuffer]()),
        backing,
        controls,
        64,
    )
    var drafts = PreparedBytePool(
        Region[DraftSlots](RegionKey[DraftSlots](), 1, size_of[ByteBuffer]()),
        backing,
        controls,
        64,
    )
    var recorder = PreparedMetricRecorder[2, 2](
        states,
        identities^,
        drafts^,
        controls.try_clone(),
        PreparedMemory(1, 4096),
    )
    var rejected = False
    try:
        recorder.record_prepared(draft, MetricValue.counter(1))
    except error:
        rejected = (
            error.memory().value().code == MemoryError.UnsupportedRunContract
        )
    assert_equal(rejected, True)
    assert_equal(recorder.series_count(), 0)


def ordinary() raises:
    var controls = PreparedMemory(16, 4096)
    var values = PreparedMemory(3, 8192)
    var snapshots = PreparedMemory(2, 8192)
    var blank = False
    try:
        _ = MetricName(String("\u00a0"), controls)
    except error:
        blank = error.metric().value().code == MetricError.EmptyName
    assert_equal(blank, True)
    var labels: Dict[String, String] = {"\u00a0": "value"}
    blank = False
    try:
        _ = MetricLabels(labels^, controls)
    except error:
        blank = error.metric().value().code == MetricError.EmptyLabel
    assert_equal(blank, True)
    var recorder = MemoryMetricRecorder(
        MetricCapacity.bounded(2), controls, values
    )
    var first = sample(String("z-count"), MetricValue.counter(1), controls)
    var second = sample(
        String("a-gauge"),
        MetricValue.gauge(GaugeValue.integer_value(Int128.min)),
        controls,
    )
    recorder.record(first)
    recorder.record(second)
    var alias = recorder.try_clone()
    recorder.record(first)
    var snapshot = alias.snapshot(snapshots)
    assert_equal(len(snapshot), 2)
    assert_equal(snapshot.get(0).descriptor.name.as_str() == "a-gauge", True)
    assert_equal(snapshot.get(0).aggregate.gauge.integer, Int128.min)
    assert_equal(snapshot.get(1).aggregate.counter_total, UInt128(2))
    var extra = sample(String("new"), MetricValue.counter(1), controls)
    var refused = False
    try:
        recorder.record(extra)
    except error:
        refused = (
            error.kind == PreparedMetricError.Metric
            and error.metric().value().code == MetricError.CapacityReached
        )
    assert_equal(refused, True)
    var env = Environment(PreparedMemory(12, 4096), alias^)
    var construction = PreparedMemory(12, 4096)
    var effect = record_metric[Environment, on_memory](first^, construction)
    assert_equal(snapshot.get(1).aggregate.counter_total, UInt128(2))
    _ = effect.run(env, Errors()).take()
    _ = effect.run(env, Errors()).take()
    var dsl_sample = MetricSample(
        second.descriptor.try_clone(), second.labels.try_clone(), second.value
    )
    comptime description = prepared[factory=metric_factory]()
    var dsl_effect = description.bind_input_once[on_memory](
        dsl_sample^, construction
    )
    _ = dsl_effect.run(env, Errors()).take()
    _ = dsl_effect^
    var updated = env.selected.snapshot(snapshots)
    assert_equal(updated.get(1).aggregate.counter_total, UInt128(4))
    assert_equal(snapshot.get(1).aggregate.counter_total, UInt128(2))
    assert_equal(env.storage.usage().active, 0)
    _ = effect^
    _ = updated^
    _ = env^
    _ = recorder^
    assert_equal(snapshot.get(1).descriptor.name.as_str() == "z-count", True)
    _ = snapshot^
    _ = extra^
    _ = second^
    assert_equal(controls.usage().active, 0)
    assert_equal(values.usage().active, 0)
    assert_equal(snapshots.usage().active, 0)
    var growing = MemoryMetricRecorder(
        MetricCapacity.unbounded(), controls, values
    )
    for index in range(5):
        var name = String(index)
        var measurement = sample(name^, MetricValue.counter(1), controls)
        growing.record(measurement)
    assert_equal(growing.series_count(), 5)
    var grown = growing.snapshot(snapshots)
    assert_equal(len(grown), 5)
    _ = growing^
    assert_equal(grown.get(4).descriptor.name.as_str() == "4", True)
    _ = grown^
    assert_equal(controls.usage().active, 0)
    assert_equal(values.usage().active, 0)
    assert_equal(snapshots.usage().active, 0)


def main() raises:
    ordinary()
    var definition_controls = PreparedMemory(16, 4096)
    var plan = MemoryPlan(100000)
    var id_slots = plan.partition(Partition[IdSlots](2, 256))
    var id_bytes = plan.partition(Partition[IdBytes](4, 128))
    var draft_slots = plan.partition(Partition[DraftSlots](2, 256))
    var controls = plan.partition(Partition[Controls](12, 1024))
    var states = plan.partition(Partition[States](1, 4096))
    var snapshots = plan.partition(Partition[Snapshots](2, 4096))
    var recorder = PreparedMetricRecorder[2, 2].prepare(
        states.select(RegionKey[States]()),
        id_slots^,
        draft_slots^,
        id_bytes.select(RegionKey[IdBytes]()),
        controls.select(RegionKey[Controls]()),
        snapshots.select(RegionKey[Snapshots]()),
        PreparedMetricCapacity(2, 2, 64, 2, 2),
    )
    _ = plan^.seal()
    assert_equal(
        PreparedMetricCapacity(2, 2, 64, 2, 2).storage_bytes[2, 2]() > 0, True
    )
    var formatting_kind = 0
    try:
        _ = recorder.reserve_series(overflow_format, .counter, .general)
    except error:
        formatting_kind = error.kind
        assert_equal(error.memory().value().code, MemoryError.ValueTooLarge)
    assert_equal(formatting_kind, PreparedMetricError.Memory)
    try:
        _ = recorder.reserve_series(refuse_format, .counter, .general)
    except error:
        formatting_kind = error.kind
    assert_equal(formatting_kind, PreparedMetricError.Formatter)
    var draft = recorder.reserve_series(t"requests", .counter, .general)
    try:
        draft.push_label("failed", overflow_format)
    except error:
        assert_equal(error.kind, PreparedMetricError.Memory)
    assert_equal(draft.count, 0)
    assert_equal(len(draft.text), 8)
    try:
        draft.push_label("failed", refuse_format)
    except error:
        assert_equal(error.kind, PreparedMetricError.Formatter)
    assert_equal(draft.count, 0)
    assert_equal(len(draft.text), 8)
    draft.push_label("z", "last")
    draft.push_label("a", "first")
    foreign_draft(draft)
    recorder.record_prepared(draft, MetricValue.counter(UInt64.max))
    recorder.record_prepared(draft, MetricValue.counter(1))
    assert_equal(recorder.series_count(), 1)
    # Rust record(sample) must work without a free draft, even at cardinality.
    var all_drafts = recorder.reserve_series("held", .counter, .general)
    var no_draft = False
    try:
        _ = recorder.reserve_series(refuse_format, .counter, .general)
    except error:
        no_draft = error.memory().value().code == MemoryError.NoSlot
    assert_equal(no_draft, True)
    var direct = sample(
        String("requests"), MetricValue.counter(2), definition_controls
    )
    var direct_labels: Dict[String, String] = {"z": "last", "a": "first"}
    direct.labels = MetricLabels(direct_labels^, definition_controls)
    recorder.record(direct)
    var label_index = 0
    for entry in direct.labels.as_map().items():
        assert_equal(entry.key == ("a" if label_index == 0 else "z"), True)
        label_index += 1
    assert_equal(label_index, 2)
    assert_equal(direct.labels.as_map().get("a").value() == "first", True)
    _ = all_drafts^
    var first = recorder.snapshot()
    assert_equal(first.count(), 1)
    assert_equal(first.get(0).aggregate.counter_total, UInt128(UInt64.max) + 3)
    assert_equal(Int(first.get(0).label_name(0)[0]), Int(UInt8(97)))
    assert_equal(Int(first.get(0).label_name(1)[0]), Int(UInt8(122)))
    recorder.record_prepared(draft, MetricValue.counter(7))
    assert_equal(first.get(0).aggregate.counter_total, UInt128(UInt64.max) + 3)
    var second = recorder.snapshot()
    assert_equal(
        second.get(0).aggregate.counter_total, UInt128(UInt64.max) + 10
    )
    var failed = 0
    try:
        _ = recorder.snapshot()
    except error:
        failed = error.memory().value().code
    assert_equal(failed, MemoryError.NoSlot)
    _ = second^
    var retained = recorder.try_clone()
    assert_equal(retained.series_count(), 1)
    var gauge = recorder.reserve_series("queue", .gauge, .queue)
    recorder.record_prepared(
        gauge, MetricValue.gauge(GaugeValue.integer_value(Int128(-7)))
    )
    for number in [inf[.float64](), nan[.float64]()]:
        var rejected = False
        try:
            recorder.record_prepared(
                gauge, MetricValue.gauge(GaugeValue.floating(number))
            )
        except error:
            rejected = error.metric().value().code == MetricError.NonFiniteGauge
        assert_equal(rejected, True)
    failed = 0
    try:
        recorder.record_prepared(
            draft, MetricValue.gauge(GaugeValue.floating(1.0))
        )
    except error:
        failed = error.metric().value().code
    assert_equal(failed, MetricError.WrongKind)
    # Resident identity capacity is full; updating an existing series still works.
    recorder.record_prepared(draft, MetricValue.counter(1))
    assert_equal(retained.series_count(), 2)
    _ = gauge^
    var extra = recorder.reserve_series("third", .counter, .general)
    failed = 0
    try:
        recorder.record_prepared(extra, MetricValue.counter(1))
    except error:
        failed = error.metric().value().code
    assert_equal(failed, MetricError.CapacityReached)
    failed = 0
    try:
        extra.push_label("duplicate", "one")
        extra.push_label("duplicate", "two")
    except error:
        failed = error.kind
    assert_equal(failed, PreparedMetricError.DuplicateLabel)
    extra.push_label("second", "two")
    try:
        extra.push_label("third", "three")
    except error:
        assert_equal(
            error.memory().value().code, MemoryError.CollectionReservationFailed
        )
    assert_equal(extra.count, 2)
    var ordered = retained.snapshot()
    assert_equal(
        StringSpan(from_utf8=ordered.series().get(0).name()) == "queue", True
    )
    assert_equal(ordered.get(0).kind() == .gauge, True)
    assert_equal(ordered.get(0).domain() == .queue, True)
    assert_equal(ordered.get(1).label_count(), 2)
    label_index = 0
    for entry in ordered.get(1).labels():
        assert_equal(entry.key == ("a" if label_index == 0 else "z"), True)
        label_index += 1
    assert_equal(label_index, 2)
    assert_equal(
        StringSpan(from_utf8=ordered.get(1).label_value(0)) == "first", True
    )
    _ = ordered^
    var aggregate = MetricAggregate.first(MetricValue.latency(Duration(3)))
    aggregate.add(MetricValue.latency(Duration(1)))
    assert_equal(aggregate.count, UInt64(2))
    assert_equal(aggregate.total.seconds(), UInt64(4))
    assert_equal(aggregate.minimum.seconds(), UInt64(1))
    assert_equal(aggregate.maximum.seconds(), UInt64(3))
    var maximum = MetricAggregate.first(MetricValue.counter(0))
    maximum.counter_total = UInt128.max
    failed = 0
    try:
        maximum.add(MetricValue.counter(1))
    except error:
        failed = error.code
    assert_equal(failed, MetricError.Overflow)
    assert_equal(maximum.counter_total, UInt128.max)
    var saturated_count = MetricAggregate.first(
        MetricValue.latency(Duration(3))
    )
    saturated_count.count = UInt64.max
    try:
        saturated_count.add(MetricValue.latency(Duration(1)))
    except error:
        assert_equal(error.code, MetricError.Overflow)
    assert_equal(saturated_count.count, UInt64.max)
    assert_equal(saturated_count.total.seconds(), UInt64(3))
    var saturated_total = MetricAggregate.first(
        MetricValue.latency(Duration(3))
    )
    saturated_total.total = Duration.maximum()
    try:
        saturated_total.add(MetricValue.latency(Duration.from_nanoseconds(1)))
    except error:
        assert_equal(error.code, MetricError.Overflow)
    assert_equal(saturated_total.count, UInt64(1))
    assert_equal(saturated_total.total == Duration.maximum(), True)
    _ = extra^
    _ = draft^
    _ = retained^
    _ = recorder^
    # The snapshot still owns immutable names/labels after its recorder retires.
    assert_equal(Int(first.get(0).name()[0]), Int(UInt8(114)))
    _ = first^
    assert_equal(states.select(RegionKey[States]()).usage().active, 0)
    assert_equal(controls.select(RegionKey[Controls]()).usage().active, 0)
    print(
        "metric: prepared identities, exact counters, ordered labels, snapshots"
        " and refusal: PASS"
    )
